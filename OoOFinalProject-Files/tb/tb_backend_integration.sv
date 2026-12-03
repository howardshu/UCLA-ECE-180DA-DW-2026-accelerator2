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
//     mv    x8, x5              ; reads x5 through the PRF
//     bit 1 of x5               -> sticky error
//     read the logits and digit
// The logits and digit are read through acc_debug_if: a STAND-IN for the
// processor-visible result path, which is still open (issue #3).
//
// Besides the results, every job checks that:
//   - activate stays low while the ACTIVATE write waits HOLD cycles to retire,
//     and rises once it retires (the CSR unit's retirement gating);
//   - each csrr writes its destination (writeback_valid, writeback_pdst), and
//     a dependent instruction reads the polled status through the PRF.
//
// sim-backend ties off the LSU port. sim-system adds a load/store smoke test
// against the real memory subsystem. Neither mode dispatches branches.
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

`ifdef TB_SYSTEM_MEMORY
    data_memory_if ram_if ();
    logic misaligned, mem_error, mem_fatal, force_reset_req;
    int ram_read_words, ram_request_stalls;

    memory_subsystem_top u_memory (
        .clk_i             (clk),
        .rst_ni            (rst_n),
        .backend_if        (mem_if),
        .main_mem_if       (ram_if),
        .misaligned_o      (misaligned),
        .mem_error_o       (mem_error),
        .quiesce_i         (1'b0),
        .drained_o         (),
        .force_reset_req_o (force_reset_req),
        .mem_fatal_o       (mem_fatal)
    );

    system_test_ram u_ram (.clk_i(clk), .rst_ni(rst_n), .bus(ram_if));

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            ram_read_words     <= 0;
            ram_request_stalls <= 0;
        end else if (ram_if.request_valid) begin
            if (!ram_if.request_ready)
                ram_request_stalls <= ram_request_stalls + 1;
            else if (!ram_if.write)
                ram_read_words <= ram_read_words + 1;
        end
    end
`else
    // The LSU is idle: it accepts nothing and returns nothing
    assign mem_if.issue_ready  = 1'b0;
    assign mem_if.busy         = 1'b0;
    assign mem_if.result_valid = 1'b0;
    assign mem_if.result       = '0;
`endif

    // ----- uop builders -----------------------------------------------------
    localparam arch_reg_t X5 = 5'd5, X6 = 5'd6, X7 = 5'd7, X8 = 5'd8;
    localparam phys_reg_t P_STATUS = 6'd33, P_LOC = 6'd34, P_LEN = 6'd35, P_COPY = 6'd36;
    localparam int HOLD = 8;    // cycles the ACTIVATE write waits before retiring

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

    // mv rd, rs1 == addi rd, rs1, 0: reads rs1 through the PRF/ready table.
    function automatic renamed_uop_t mv(input arch_reg_t rd, input phys_reg_t pd,
                                        input arch_reg_t rs1, input phys_reg_t ps1);
        renamed_uop_t u = '0;
        u.decoded.uop_class     = UOP_ALU;
        u.decoded.alu_op        = ALU_ADD;
        u.decoded.operand_a_sel = OPA_RS1;
        u.decoded.operand_b_sel = OPB_ZERO;
        u.decoded.rs1           = rs1;
        u.decoded.uses_rs1      = 1'b1;
        u.psrc1                 = ps1;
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
    int       gate_errors = 0, gate_jobs = 0;     // retirement gating (item: activate)
    int       wb_errors = 0, wb_reads = 0;        // csrr writeback
    int       cycle = 0;
    always @(posedge clk) cycle++;

    // Dispatch one uop as the ROB head and wait for its completion record.
    task automatic issue(input renamed_uop_t uop_in, output execution_result_t rec);
        renamed_uop_t uop;
        int guard;
        logic got;
        uop         = uop_in;
        uop.rob_tag = tag_q;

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

        // Wait for this tag on either completion channel. An instruction whose
        // source is never written back would wait here forever.
        got = 1'b0;
        rec = '0;
        guard = 0;
        while (!got) begin
            if (fb_if.completion_valid_0 && fb_if.completion_0.rob_tag == tag_q) begin
                got = 1'b1; rec = fb_if.completion_0;
            end else if (fb_if.completion_valid_1 && fb_if.completion_1.rob_tag == tag_q) begin
                got = 1'b1; rec = fb_if.completion_1;
            end
            @(negedge clk);
            if (++guard > 1000)
                $fatal(1, "no completion for ROB tag %0d (a source register was never written back?)",
                       tag_q);
        end
    endtask

    // Retire the head and move it on.
    task automatic retire();
        fb_if.retire_valid = 1'b1;
        fb_if.retire_tag   = tag_q;
        @(negedge clk);
        fb_if.retire_valid = 1'b0;
        tag_q = increment_rob_tag(tag_q, 2'd1);
        instructions++;
    endtask

    task automatic exec(input renamed_uop_t uop, output logic [31:0] value);
        execution_result_t rec;
        issue(uop, rec);
        value = rec.value;
        retire();
    endtask

    // ----- result readback (stand-in for issue #3) --------------------------
    task automatic dbg_res(input int idx, output logic [31:0] data);
        @(negedge clk);
        acc_dbg.sel  = MEM_RES;
        acc_dbg.addr = 11'(idx);
        @(negedge clk);
        data = acc_dbg.rdata;
    endtask

    // RES[0..11] (ten logits, the digit, MAGIC) against expected.hex.
    task automatic check_res(input logic [31:0] expected [RES_WORDS], output int errs);
        logic [31:0] got;
        errs = 0;
        for (int i = 0; i <= RES_MAGIC; i++) begin
            dbg_res(i, got);
            if (got !== expected[i]) begin
                if (errs < 3) $display("      RES[%0d] got %08h expected %08h", i, got, expected[i]);
                errs++;
            end
        end
    endtask

    // ----- one job: the program above ----------------------------------------
    task automatic start_job(input logic [31:0] offset, input logic [31:0] length);
        logic [31:0] unused;
        execution_result_t rec;
        int errs, guard;
        exec(li(X6, P_LOC, offset),                    unused);
        exec(li(X7, P_LEN, length),                    unused);
        exec(csrw(CSR_ACC_MEMORY_LOCATION, X6, P_LOC), unused);
        exec(csrw(CSR_ACC_LENGTH,          X7, P_LEN), unused);

        // ACTIVATE completes, then waits HOLD cycles before it retires. The
        // accelerator must not start until the retirement.
        errs = 0;
        issue(csrwi(CSR_ACC_ACTIVATE, 5'd1), rec);
        for (int i = 0; i < HOLD; i++) begin
            if (csr_if.activate !== 1'b0) errs++;
            @(negedge clk);
        end
        if (csr_if.activate !== 1'b0) errs++;
        retire();
        guard = 0;
        while (csr_if.activate !== 1'b1 && guard < 4) begin
            @(negedge clk);
            guard++;
        end
        if (csr_if.activate !== 1'b1) errs++;
        if (errs != 0)
            $display("      activate: rose before retirement or not after it (%0d errors)", errs);
        gate_errors += errs;
        gate_jobs++;
    endtask

    // Poll until idle. Every csrr must write x5; afterwards mv x8, x5 reads
    // the last status back through the PRF.
    int idle_cycle;     // cycle count when the last poll saw bit 0 clear

    task automatic wait_idle(output logic [31:0] status, output int polls);
        execution_result_t rec;
        logic [31:0] copy;
        polls = 0;
        do begin
            issue(csrr(CSR_ACC_ACTIVATE, X5, P_STATUS), rec);
            retire();
            status = rec.value;
            polls++;
            wb_reads++;
            if (!rec.writeback_valid || rec.writeback_pdst != P_STATUS) wb_errors++;
        end while (status[0] && polls < 10_000);
        idle_cycle = cycle;
        exec(mv(X8, P_COPY, X5, P_STATUS), copy);
        wb_reads++;
        if (copy !== status) begin
            $display("      mv x8, x5 read %08h, csrr returned %08h", copy, status);
            wb_errors++;
        end
    endtask

    function automatic void report(input string what, input int errs);
        checks++;
        errors += errs;
        if (errs == 0) $display("  ok   %s", what);
        else           $display("  FAIL %s (%0d errors)", what, errs);
    endfunction

`ifdef TB_SYSTEM_MEMORY
    // Use x6 as the base, x7 as the store source, and x5 as the load destination.
    function automatic renamed_uop_t memory_uop(input mem_cmd_e cmd,
                                            input mem_size_e size,
                                            input logic [31:0] offset);
        renamed_uop_t u = '0;
        u.decoded.mem_cmd   = cmd;
        u.decoded.mem_size  = size;
        u.decoded.immediate = offset;
        u.decoded.rs1       = X6;
        u.decoded.uses_rs1   = 1'b1;
        u.psrc1             = P_LOC;
        if (cmd == MEM_STORE) begin
            u.decoded.uop_class = UOP_STORE;
            u.decoded.rs2       = X7;
            u.decoded.uses_rs2  = 1'b1;
            u.psrc2             = P_LEN;
        end else begin
            u.decoded.uop_class = UOP_LOAD;
            u.decoded.rd        = X5;
            u.decoded.writes_rd = 1'b1;
            u.pdst              = P_STATUS;
            u.has_destination   = 1'b1;
        end
        return u;
    endfunction

    task automatic check_cpu_memory();
        execution_result_t rec;
        logic [31:0] value;

        exec(li(X6, P_LOC, 32'h40), value);
        issue(memory_uop(MEM_LOAD, MEM_WORD, 32'd0), rec);
        retire();
        report("cold LW refilled one line from stalled RAM",
            (rec.writeback_valid && rec.writeback_pdst == P_STATUS &&
                rec.value === 32'hCAFE_0040 &&
                ram_read_words == mem_pkg::WORDS_PER_LINE &&
                ram_request_stalls > 0) ? 0 : 1);

        exec(li(X7, P_LEN, 32'h1234_5678), value);
        issue(memory_uop(MEM_STORE, MEM_WORD, 32'd0), rec);
        retire();
        report("SW completed without register writeback", rec.writeback_valid ? 1 : 0);

        exec(li(X7, P_LEN, 32'hA5), value);
        issue(memory_uop(MEM_STORE, MEM_BYTE, 32'd1), rec);
        retire();
        report("SB completed without register writeback", rec.writeback_valid ? 1 : 0);

        issue(memory_uop(MEM_LOAD, MEM_WORD, 32'd0), rec);
        retire();
        exec(mv(X8, P_COPY, X5, P_STATUS), value);
        report($sformatf("SW/SB -> LW -> dependent MV returned %08h", value),
            (rec.writeback_valid && rec.writeback_pdst == P_STATUS &&
                rec.value === 32'h1234_A578 && value === 32'h1234_A578) ? 0 : 1);
        report("memory subsystem reported no faults",
            (misaligned || mem_error || mem_fatal || force_reset_req) ? 1 : 0);
    endtask
`endif

    string root;

    // Full job on one vector; checks status and RES[0..11].
    task automatic classify(input string vec, input logic [31:0] offset);
        logic [31:0] expected [RES_WORDS];
        logic [31:0] status, digit;
        int polls, errs, rerrs, cyc0, cycles;
        xmem.load({root, "/", vec});
        $readmemh({root, "/", vec, "/expected.hex"}, expected);
        cyc0 = cycle;
        start_job(offset, IMG_PIXELS);
        wait_idle(status, polls);
        cycles = idle_cycle - cyc0;     // program start to the poll that saw idle
        errs = (status[1:0] == 2'b00) ? 0 : 1;
        check_res(expected, rerrs);
        dbg_res(RES_ARGMAX, digit);
        report($sformatf("%-10s digit %0d  status %02b  %4d polls  %5d cycles to idle",
                         vec, digit, status[1:0], polls, cycles), errs + rerrs);
    endtask

    initial begin
        logic [31:0] expected [RES_WORDS];
        logic [31:0] status, v;
        int polls, errs, rerrs;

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

    `ifdef TB_SYSTEM_MEMORY
        $display("=== sim-system: real LSU/L1/L2 with test RAM ===");
        check_cpu_memory();
    `endif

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
        //    location reaches the CSR but not the running job. With v0_box's
        //    weights both image slots predict 7, so all logits are compared.
        xmem.load({root, "/v0_box"});
        $readmemh({root, "/v0_box/expected.hex"}, expected);
        start_job(32'h000, IMG_PIXELS);
        exec(csrwi(CSR_ACC_ACTIVATE, 5'd1), v);
        exec(li(X6, P_LOC, 32'h400), v);
        exec(csrw(CSR_ACC_MEMORY_LOCATION, X6, P_LOC), v);
        wait_idle(status, polls);
        check_res(expected, rerrs);
        exec(csrr(CSR_ACC_MEMORY_LOCATION, X5, P_STATUS), v);
        errs = rerrs + ((status[1:0] == 2'b00) ? 0 : 1) + ((v === 32'h400) ? 0 : 1);
        report($sformatf("mid-job activate and location writes: running job unchanged, location reads %03h",
                         v), errs);

        // 5. the checks made on every job above
        report($sformatf("activate rose only after the ACTIVATE write retired (%0d jobs, %0d-cycle hold)",
                         gate_jobs, HOLD), gate_errors);
        report($sformatf("every csrr wrote x5, and mv x8, x5 read it back (%0d reads)", wb_reads),
               wb_errors);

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
