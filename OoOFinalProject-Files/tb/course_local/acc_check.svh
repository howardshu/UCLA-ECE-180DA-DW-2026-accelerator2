// STAND-IN -- the course has not released acc_check.svh yet.
//
// tb/tb_accelerator.sv `includes this file inside the module, so these tasks
// see acc_dbg, clk and golden directly. They read the accelerator's memories
// through acc_debug_if (one cycle of latency) and compare byte by byte, the
// way the course testbench describes:
//
//   dbg_idle()              park the debug port
//   check_result(dir, e)    RES[0..11] against <dir>/expected.hex
//   check_layer(n, e)       n = 1/2/3/4: ACT_A/ACT_B/ACT_A/ACT_B against
//                           golden.a1/p1/a2/p2
//
// Used only by `make sim-course-local`. Delete when the course file appears.

task automatic dbg_idle();
    acc_dbg.sel  = MEM_RES;
    acc_dbg.addr = '0;
endtask

task automatic dbg_rd(input mem_sel_e sel, input int addr, output logic [31:0] data);
    @(negedge clk);
    acc_dbg.sel  = sel;
    acc_dbg.addr = 11'(addr);
    @(negedge clk);
    data = acc_dbg.rdata;
endtask

task automatic check_result(input string dir, output int errs);
    logic [31:0] exp [RES_WORDS];
    logic [31:0] got;
    $readmemh({dir, "/expected.hex"}, exp);
    errs = 0;
    for (int i = 0; i <= RES_MAGIC; i++) begin
        dbg_rd(MEM_RES, i, got);
        if (got !== exp[i]) begin
            if (errs < 4) $display("    RES[%0d] got %08h expected %08h", i, got, exp[i]);
            errs++;
        end
    end
    dbg_idle();
endtask

task automatic check_layer(input int n, output int errs);
    mem_sel_e    sel;
    int          count;
    logic [31:0] got;
    logic [7:0]  exp;
    sel   = (n == 1 || n == 3) ? MEM_ACT_A : MEM_ACT_B;
    count = n == 1 ? A1_ELEMS : n == 2 ? P1_ELEMS : n == 3 ? A2_ELEMS : P2_ELEMS;
    errs  = 0;
    for (int i = 0; i < count; i++) begin
        case (n)
            1:       exp = golden.a1[i];
            2:       exp = golden.p1[i];
            3:       exp = golden.a2[i];
            default: exp = golden.p2[i];
        endcase
        dbg_rd(sel, i, got);
        if (got !== {24'd0, exp}) begin
            if (errs < 4) $display("    layer %0d byte %0d got %0d expected %0d", n, i, got, exp);
            errs++;
        end
    end
    dbg_idle();
endtask
