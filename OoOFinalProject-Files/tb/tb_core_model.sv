// ===========================================================================
// tb_core_model.sv -- integration progress: the accelerator driven the way
// the RISC-V core will drive it, through a behavioral model of the backend
// team's CSR unit.
//
// The CSR unit model follows common/accelerator_pkg.sv:
//   0x7c0 ACTIVATE  bit 0: requested/running; hardware clears it when the
//                          job finishes (done seen).
//                   bit 1: sticky completion error, read-only to software.
//                   An idle write takes bit 0 and clears the error.
//   0x7c1 MEMORY_LOCATION, 0x7c2 LENGTH: job configuration.
// It drives csr_accelerator_if exactly as the real unit will: activate is
// bit 0, held until done, so the accelerator's done/activate handshake
// completes.
//
// The "program" is the instruction sequence the core will run:
//     csrw 0x7c1, offset ; csrw 0x7c2, 784 ; csrw 0x7c0, 1
//     loop: csrr t0, 0x7c0 ; andi t0, t0, 1 ; bnez t0, loop
//     csrr t0, 0x7c0 ; andi t0, t0, 2      -> error?
//     read the digit
// The digit is read through acc_debug_if RES[10]. That is a STAND-IN for the
// processor-visible result path, which the backend team has not agreed yet
// (issue #3).
//
//   +vectors=<dir>   course tb/vectors directory (required)
// ===========================================================================
module tb_core_model;

    import accelerator_pkg::*;      // CSR addresses
    import accelerator_cnn_pkg::*;

    logic clk = 0;
    logic rst_n;
    always #5 clk = ~clk;

    csr_accelerator_if csr_if  ();
    cnn_mem_if         xmem_if ();
    acc_debug_if       acc_dbg ();

    cnn_ext_mem #(.REGISTERED_READ(1'b0)) xmem (
        .clk_i (clk),
        .bus   (xmem_if)
    );

    accelerator_top dut (
        .clk_i        (clk),
        .rst_ni       (rst_n),
        .csr          (csr_if),
        .xmem         (xmem_if),
        .dbg          (acc_dbg),
        .dbg_busy_o   (),
        .dbg_cycles_o ()
    );

    // ----- behavioral CSR unit ---------------------------------------------
    logic [31:0] csr_activate, csr_location, csr_length;

    assign csr_if.activate        = csr_activate[0];
    assign csr_if.memory_location = csr_location;
    assign csr_if.length          = csr_length;

    // Hardware side: a finished job clears bit 0 and records the error.
    always @(posedge clk) begin
        if (!rst_n) begin
            csr_activate <= '0;
        end else if (csr_activate[0] && csr_if.done) begin
            csr_activate[0] <= 1'b0;
            if (csr_if.error) csr_activate[1] <= 1'b1;
        end
    end

    // Software side: one CSR instruction per call, committed at a negedge.
    task automatic csr_write(input logic [11:0] addr, input logic [31:0] data);
        @(negedge clk);
        unique case (addr)
            CSR_ACC_ACTIVATE: if (!csr_activate[0]) begin
                csr_activate[0] = data[0];
                csr_activate[1] = 1'b0;       // an idle write clears error
            end
            CSR_ACC_MEMORY_LOCATION: csr_location = data;
            CSR_ACC_LENGTH:          csr_length   = data;
            default: ;
        endcase
    endtask

    task automatic csr_read(input logic [11:0] addr, output logic [31:0] data);
        @(negedge clk);
        unique case (addr)
            CSR_ACC_ACTIVATE:        data = csr_activate;
            CSR_ACC_MEMORY_LOCATION: data = csr_location;
            CSR_ACC_LENGTH:          data = csr_length;
            default:                 data = '0;
        endcase
    endtask

    // Stand-in for the result CSR proposed in issue #3.
    task automatic read_digit(output logic [31:0] digit);
        @(negedge clk);
        acc_dbg.sel  = MEM_RES;
        acc_dbg.addr = 11'(RES_ARGMAX);
        @(negedge clk);
        digit = acc_dbg.rdata;
    endtask

    // ----- the program -------------------------------------------------------
    int errors = 0, jobs = 0;

    task automatic run_program(input logic [31:0] offset, input logic [31:0] length,
                               output logic [31:0] status, output logic [31:0] digit,
                               output int polls);
        logic [31:0] v;
        csr_write(CSR_ACC_MEMORY_LOCATION, offset);
        csr_write(CSR_ACC_LENGTH, length);
        csr_write(CSR_ACC_ACTIVATE, 32'd1);
        polls = 0;
        do begin
            csr_read(CSR_ACC_ACTIVATE, v);
            polls++;
        end while (v[0] && polls < 100_000);
        status = v;
        read_digit(digit);
    endtask

    string root;

    task automatic classify(input string vec, input logic [31:0] offset);
        logic [31:0] expected [RES_WORDS];
        logic [31:0] status, digit;
        int polls;
        xmem.load({root, "/", vec});
        $readmemh({root, "/", vec, "/expected.hex"}, expected);
        run_program(offset, IMG_PIXELS, status, digit, polls);
        jobs++;
        if (status[0] || status[1] || digit !== expected[RES_ARGMAX]) begin
            $display("  FAIL %-12s digit %0d (expected %0d) status %02b",
                     vec, digit, expected[RES_ARGMAX], status[1:0]);
            errors++;
        end else begin
            $display("  ok   %-12s digit %0d   status %02b   %0d polls",
                     vec, digit, status[1:0], polls);
        end
    endtask

    initial begin
        logic [31:0] status, digit;
        int polls;
        if (!$value$plusargs("vectors=%s", root)) begin
            $display("tb_core_model: pass +vectors=<course tb/vectors dir>");
            $fatal(1);
        end
        $display("=== tb_core_model: core program -> CSR unit model -> accelerator ===");
        csr_activate = '0; csr_location = '0; csr_length = '0;
        acc_dbg.sel = MEM_RES; acc_dbg.addr = '0;
        rst_n = 0;
        repeat (4) @(posedge clk);
        @(negedge clk);
        rst_n = 1;

        classify("v0_box",    32'h000);
        classify("v1_ramp",   32'h000);
        classify("v2_random", 32'h000);
        classify("v3_zeros",  32'h000);
        classify("v4_ones",   32'h000);
        classify("v5_offset", 32'h400);

        // A bad length must finish with the sticky error bit set ...
        run_program(32'h000, 32'd123, status, digit, polls);
        jobs++;
        if (status[0] || !status[1]) begin
            $display("  FAIL bad length: status %02b, expected 10", status[1:0]);
            errors++;
        end else begin
            $display("  ok   bad length   status %02b   (sticky error set)", status[1:0]);
        end
        // ... which the next job's idle write clears.
        classify("v2_random", 32'h000);

        $display("");
        if (errors == 0) $display("TB_CORE_MODEL PASS (%0d jobs)", jobs);
        else             $fatal(1, "TB_CORE_MODEL FAIL (%0d of %0d jobs)", errors, jobs);
        $finish;
    end

    initial begin
        #50_000_000;
        $display("TB_CORE_MODEL TIMEOUT");
        $fatal(1);
    end

endmodule
