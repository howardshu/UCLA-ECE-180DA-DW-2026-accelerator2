// STAND-IN -- the course has not released cnn_golden_model yet.
//
// tb/tb_accelerator.sv instantiates `cnn_golden_model golden ();`, calls
// golden.load(dir) and golden.run(offset), then compares the accelerator's
// memories against golden.a1/p1/a2/p2. This stand-in does not recompute the
// network: load() reads the course's own golden_*.hex files for the vector,
// which model/cnn_ref.py (make model) reproduces bit for bit, and run() has
// nothing left to do.
//
// Used only by `make sim-course-local`. Delete when the course file appears.

module cnn_golden_model;
    import accelerator_cnn_pkg::*;

    logic [7:0] a1 [A1_ELEMS];
    logic [7:0] p1 [P1_ELEMS];
    logic [7:0] a2 [A2_ELEMS];
    logic [7:0] p2 [P2_ELEMS];

    task automatic load(input string dir);
        $readmemh({dir, "/golden_a1.hex"}, a1);
        $readmemh({dir, "/golden_p1.hex"}, p1);
        $readmemh({dir, "/golden_a2.hex"}, a2);
        $readmemh({dir, "/golden_p2.hex"}, p2);
    endtask

    // verilator lint_off UNUSEDSIGNAL
    task automatic run(input logic [31:0] offset);
    endtask
    // verilator lint_on UNUSEDSIGNAL
endmodule
