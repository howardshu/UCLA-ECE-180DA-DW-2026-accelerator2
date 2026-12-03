// ===========================================================================
// tb_backend_integration.sv -- the accelerator driven by the backend group's
// real RTL.
//
// backend_top (backend/, the backend group's code, unmodified) and our
// accelerator_top share one csr_accelerator_if, exactly as in the full core.
// This testbench plays the frontend and ROB: it dispatches one renamed uop at
// a time over frontend_backend_if, makes it the ROB head, waits for its
// completion on the CDB, then retires it. So every CSR instruction goes
// through the backend's issue queue, PRF, CSR unit and completion arbiter,
// and the accelerator starts only when the activate write retires.
//
// The program per job (x6, x7 hold the configuration, x5 the status):
//     li    x6, offset          ; ALU uop
//     li    x7, 784             ; ALU uop
//     csrw  0x7c1, x6           ; MEMORY_LOCATION
//     csrw  0x7c2, x7           ; LENGTH
//     csrwi 0x7c0, 1            ; ACTIVATE (takes effect at retirement)
//  1: csrr  x5, 0x7c0 ; bit 0 set -> 1   (busy)
//     bit 1 of the last x5     -> sticky error
//     read the digit
// The digit and logits are read through acc_debug_if: a STAND-IN for the
// processor-visible result path, which is still open (issue #3).
//
// Nothing drives branches or loads: the LSU port is idle and no uop is under
// an unresolved branch.
//
//   +vectors=<dir>   course tb/vectors directory (required)
//   -GSYNC=1         run cnn_ext_mem with REGISTERED_READ=1
// ===========================================================================
module tb_backend_integration #(
    parameter bit SYNC = 1'b0
);

    import rv32_ooo_pkg::*;
    import accelerator_pkg::*;
    import accelerator_cnn_pkg::*;

    logic clk = 0;
    logic rst_n;
    always #5 clk = ~clk;

    // ----- the shared system ------------------------------------------------
    frontend_backend_if fb_if (.clk_i(clk), .rst_ni(rst_n));
    backend_memory_if   mem_if ();
    csr_accelerator_if  csr_if ();
    cnn_mem_if          xmem_if ();
    acc_debug_if        acc_dbg ();

    cnn_ext_mem #(.REGISTERED_READ(SYNC)) xmem (
        .clk_i (clk),
        .bus   (xmem_if)
    );

    backend_top u_backend (
        .fb_if  (fb_if),
        .mem_if (mem_if),
        .acc_if (csr_if)
    );

    accelerator_top #(.XMEM_REGISTERED_READ(SYNC)) u_acc (
        .clk_i        (clk),
        .rst_ni       (rst_n),
        .csr          (csr_if),
        .xmem         (xmem_if),
        .dbg          (acc_dbg),
        .dbg_busy_o   (),
        .dbg_cycles_o ()
    );

    // The LSU is idle: it accepts nothing and returns nothing.
    assign mem_if.issue_ready  = 1'b0;
    assign mem_if.busy         = 1'b0;
    assign mem_if.result_valid = 1'b0;
    assign mem_if.result       = '0;

    // ----- uop builders -----------------------------------------------------
    localparam arch_reg_t X5 = 5'd5, X6 = 5'd6, X7 = 5'd7;
    localparam phys_reg_t P_STATUS = 6'd33, P_LOC = 6'd34, P_LEN = 6'd35;

    function automatic renamed_uop_t li(input arch_reg_t rd, input phys_reg_t pd,
                                        input logic [31:0] value);
        renamed_uop_t u = '0;
        u.decoded.uop_class     = UOP_ALU;
        u.decoded.alu_op        = ALU_ADD;
        u.decoded.operand_a_sel = OPA_ZERO;
        u.decoded.operand_b_sel = OPB_IMM;
        u.decoded.immediate     = value;
        u.decoded.rd            = rd;
        u.decoded.writes_rd     = 1'b1;
        u.pdst                  = pd;
        u.has_destination       = 1'b1;
        return u;
    endfunction

    function automatic renamed_uop_t csrw(input logic [11:0] addr,
                                          input arch_reg_t rs1, input phys_reg_t ps1);
        renamed_uop_t u = '0;
        u.decoded.uop_class   = UOP_CSR;
        u.decoded.csr_cmd     = CSR_RW;
        u.decoded.csr_address = addr;
        u.decoded.rs1         = rs1;
        u.decoded.uses_rs1    = 1'b1;
        u.psrc1               = ps1;
        return u;
    endfunction

    function automatic renamed_uop_t csrwi(input logic [11:0] addr, input logic [4:0] imm);
        renamed_uop_t u = '0;
        u.decoded.uop_class          = UOP_CSR;
        u.decoded.csr_cmd            = CSR_RW;
        u.decoded.csr_address        = addr;
        u.decoded.csr_uses_immediate = 1'b1;
        u.decoded.csr_immediate      = imm;
        return u;
    endfunction

    // csrr rd, addr == csrrs rd, addr, x0: reads without writing.
    function automatic renamed_uop_t csrr(input logic [11:0] addr,
                                          input arch_reg_t rd, input phys_reg_t pd);
        renamed_uop_t u = '0;
        u.decoded.uop_class   = UOP_CSR;
        u.decoded.csr_cmd     = CSR_RS;
        u.decoded.csr_address = addr;
        u.decoded.uses_rs1    = 1'b1;      // rs1 = x0 -> p0, always ready, value 0
        u.decoded.rd          = rd;
        u.decoded.writes_rd   = 1'b1;
        u.pdst                = pd;
        u.has_destination     = 1'b1;
        return u;
    endfunction

    // ----- frontend + ROB model: one instruction in flight ------------------
    rob_tag_t tag_q;
    int       errors = 0, checks = 0, instructions = 0;
    int       cycle = 0;
    always @(posedge clk) cycle++;

    task automatic exec(input renamed_uop_t uop_in, output logic [31:0] value);
        renamed_uop_t uop;
        int guard;
        logic got;
        uop         = uop_in;
        uop.rob_tag = tag_q;

        // Dispatch on lane 0; the oldest unretired instruction is the head.
        @(negedge clk);
        fb_if.rob_head_tag    = tag_q;
        fb_if.dispatch_bundle = '{lane0: uop, lane1: '0};
        fb_if.dispatch_count  = 2'd1;
        guard = 0;
        forever begin
            #1;
            if (fb_if.dispatch_accept_count == 2'd1) break;
            @(negedge clk);
            if (++guard > 1000) $fatal(1, "dispatch never accepted");
        end
        @(negedge clk);
        fb_if.dispatch_count  = 2'd0;
        fb_if.dispatch_bundle = '0;

        // Wait for this tag on either completion channel.
        got = 1'b0;
        value = '0;
        guard = 0;
        while (!got) begin
            if (fb_if.completion_valid_0 && fb_if.completion_0.rob_tag == tag_q) begin
                got = 1'b1; value = fb_if.completion_0.value;
            end else if (fb_if.completion_valid_1 && fb_if.completion_1.rob_tag == tag_q) begin
                got = 1'b1; value = fb_if.completion_1.value;
            end
            @(negedge clk);
            if (++guard > 1000) $fatal(1, "no completion for ROB tag %0d", tag_q);
        end

        // Retire it, then move the head on.
        fb_if.retire_valid = 1'b1;
        fb_if.retire_tag   = tag_q;
        @(negedge clk);
        fb_if.retire_valid = 1'b0;
        tag_q = increment_rob_tag(tag_q, 2'd1);
        instructions++;
    endtask

    // ----- result readback (stand-in for issue #3) --------------------------
    task automatic dbg_res(input int idx, output logic [31:0] data);
        @(negedge clk);
        acc_dbg.sel  = MEM_RES;
        acc_dbg.addr = 11'(idx);
        @(negedge clk);
        data = acc_dbg.rdata;
    endtask

    // ----- one job: the program above ----------------------------------------
    task automatic start_job(input logic [31:0] offset, input logic [31:0] length);
        logic [31:0] unused;
        exec(li(X6, P_LOC, offset),               unused);
        exec(li(X7, P_LEN, length),               unused);
        exec(csrw(CSR_ACC_MEMORY_LOCATION, X6, P_LOC), unused);
        exec(csrw(CSR_ACC_LENGTH,          X7, P_LEN), unused);
        exec(csrwi(CSR_ACC_ACTIVATE, 5'd1),       unused);
    endtask

    task automatic wait_idle(output logic [31:0] status, output int polls);
        polls = 0;
        do begin
            exec(csrr(CSR_ACC_ACTIVATE, X5, P_STATUS), status);
            polls++;
        end while (status[0] && polls < 10_000);
    endtask

    function automatic void report(input string what, input int errs);
        checks++;
        errors += errs;
        if (errs == 0) $display("  ok   %s", what);
        else           $display("  FAIL %s (%0d errors)", what, errs);
    endfunction

    string root;

    // Full job on one vector; checks status, every logit, the digit and MAGIC.
    task automatic classify(input string vec, input logic [31:0] offset);
        logic [31:0] expected [RES_WORDS];
        logic [31:0] status, got;
        int polls, errs, cyc0;
        xmem.load({root, "/", vec});
        $readmemh({root, "/", vec, "/expected.hex"}, expected);
        cyc0 = cycle;
        start_job(offset, IMG_PIXELS);
        wait_idle(status, polls);
        errs = (status[1:0] == 2'b00) ? 0 : 1;
        for (int i = 0; i <= RES_MAGIC; i++) begin
            dbg_res(i, got);
            if (got !== expected[i]) begin
                if (errs < 3) $display("      RES[%0d] got %08h expected %08h", i, got, expected[i]);
                errs++;
            end
        end
        dbg_res(RES_ARGMAX, got);
        report($sformatf("%-10s digit %0d  status %02b  %4d polls  %5d cycles",
                         vec, got, status[1:0], polls, cycle - cyc0), errs);
    endtask

    initial begin
        logic [31:0] status, v;
        int polls, errs;

        if (!$value$plusargs("vectors=%s", root)) begin
            $display("tb_backend_integration: pass +vectors=<course tb/vectors dir>");
            $fatal(1);
        end
        $display("=== tb_backend_integration: backend_top (backend group) + accelerator_top, REGISTERED_READ=%0d ===",
                 SYNC);

        fb_if.dispatch_count  = '0;
        fb_if.dispatch_bundle = '0;
        fb_if.rob_head_tag    = '0;
        fb_if.retire_valid    = 1'b0;
        fb_if.retire_tag      = '0;
        acc_dbg.sel  = MEM_RES;
        acc_dbg.addr = '0;
        tag_q = '0;
        rst_n = 1'b0;
        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1'b1;

        // 1. every course vector through the real CSR path
        classify("v0_box",    32'h000);
        classify("v1_ramp",   32'h000);
        classify("v2_random", 32'h000);
        classify("v3_zeros",  32'h000);
        classify("v4_ones",   32'h000);
        classify("v5_offset", 32'h400);

        // 2. configuration CSRs read back what the program wrote
        errs = 0;
        exec(csrr(CSR_ACC_MEMORY_LOCATION, X5, P_STATUS), v);
        if (v !== 32'h400) errs++;
        exec(csrr(CSR_ACC_LENGTH, X5, P_STATUS), v);
        if (v !== IMG_PIXELS) errs++;
        report("csrr 0x7c1 / 0x7c2 read back the configuration", errs);

        // 3. bad length: the job completes with the sticky error bit ...
        start_job(32'h000, 32'd123);
        wait_idle(status, polls);
        report($sformatf("bad length ends with status %02b (expected 10)", status[1:0]),
               (status[1:0] == 2'b10) ? 0 : 1);
        // ... which the next activate clears
        classify("v2_random", 32'h000);

        // 4. writes while a job runs: a second activate is ignored, and a new
        //    location only takes effect on the next job
        xmem.load({root, "/v0_box"});
        start_job(32'h000, IMG_PIXELS);
        exec(csrwi(CSR_ACC_ACTIVATE, 5'd1), v);
        exec(li(X6, P_LOC, 32'h400), v);
        exec(csrw(CSR_ACC_MEMORY_LOCATION, X6, P_LOC), v);
        wait_idle(status, polls);
        dbg_res(RES_ARGMAX, v);
        report($sformatf("mid-job activate and location writes ignored (digit %0d, expected 7)", v),
               (status[1:0] == 2'b00 && v == 32'd7) ? 0 : 1);

        $display("");
        if (errors == 0)
            $display("TB_BACKEND_INTEGRATION PASS (%0d checks, %0d instructions retired)",
                     checks, instructions);
        else
            $fatal(1, "TB_BACKEND_INTEGRATION FAIL (%0d errors across %0d checks)", errors, checks);
        $finish;
    end

    initial begin
        #100_000_000;
        $display("TB_BACKEND_INTEGRATION TIMEOUT");
        $fatal(1);
    end

endmodule
