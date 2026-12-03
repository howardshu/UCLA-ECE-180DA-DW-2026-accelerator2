// ===========================================================================
// tb_team.sv -- our own accelerator testbench.
//
// Mirrors the checks in the course tb/tb_accelerator.sv, which cannot run
// yet (it needs acc_check.svh, cnn_golden_model and the real acc_debug_if),
// and adds a few of our own. Golden data comes straight from the course
// vector directories.
//
//   +vectors=<dir>   course tb/vectors directory (required)
//   +bringup=N       replace the final RES readback with a check of layer N:
//                    1=a1 and 2=p1 (stream checks; a1 is never stored and p1
//                    is overwritten by p2), 3=a2 (ACT_A readback), 4=p2
//                    (ACT_B readback). All four layer streams are still
//                    checked during every job. Default: full checks.
//   +team_vectors=<dir>  also run our own vectors (tb/vectors_team): argmax
//                    ties and an unaligned image offset
//   +phases          print each job's cycle count per phase
//   +only=<vector>   run just that course vector (with +trace: waveform)
//   +offset=N        image offset for +only (make wave reads it from the
//                    vector's summary.txt); default 0
//   +trace=<file>    dump a VCD of the job (build with --trace; make wave)
//   -GSYNC=1         run cnn_ext_mem with REGISTERED_READ=1
//   -GSTALL_SEED=N   (N != 0) pseudo-random source stalls inside the conv
//                    engine; every check must still pass
// ===========================================================================
module tb_team #(
    parameter bit          SYNC       = 1'b0,
    parameter int unsigned STALL_SEED = 0
);

    import accelerator_cnn_pkg::*;

    logic clk = 0;
    logic rst_n;
    always #5 clk = ~clk;

    csr_accelerator_if csr_if  ();
    cnn_mem_if         xmem_if ();
    acc_debug_if       acc_dbg ();

    cnn_ext_mem #(.REGISTERED_READ(SYNC)) xmem (
        .clk_i (clk),
        .bus   (xmem_if)
    );

    logic        dut_busy;
    logic [31:0] dut_cycles;

    accelerator_top #(.XMEM_REGISTERED_READ(SYNC), .STALL_SEED(STALL_SEED)) dut (
        .clk_i        (clk),
        .rst_ni       (rst_n),
        .csr          (csr_if),
        .xmem         (xmem_if),
        .dbg          (acc_dbg),
        .dbg_busy_o   (dut_busy),
        .dbg_cycles_o (dut_cycles)
    );

    string vec_root;
    string cur_root;     // directory load_vector reads from
    string team_root;
    int    bringup;
    int    total_errors = 0;
    int    total_checks = 0;

    // ----- golden data for the currently loaded vector ----------------------
    logic [7:0]  gold_a1 [A1_ELEMS];
    logic [7:0]  gold_p1 [P1_ELEMS];
    logic [7:0]  gold_a2 [A2_ELEMS];
    logic [7:0]  gold_p2 [P2_ELEMS];
    logic [31:0] gold_res [RES_WORDS];

    // Check every layer's output as it is produced, in raster order, and
    // verify the count, catching missing or duplicate outputs. Values are
    // compared in byte (HWC) space against the golden files, so a packing bug
    // cannot hide in both the RTL and the testbench.
    //   stage 0: a1 at the conv array output during conv1 (a1 is never stored)
    //   stage 1: p1 words written to ACT_B during conv1
    //   stage 2: a2 words written to ACT_A during conv2
    //   stage 3: p2 words copied into ACT_B at the end of conv2
    // The four checks are independent: several can fire in the same cycle.
    // Every hierarchical path into the DUT is defined here.
`define DUT_LAYER   dut.layer
`define CONV        dut.u_conv
`define FC          dut.u_fc
`define CONV_STALL  dut.conv_stall
`define RQ_VALID    dut.conv_rq_valid
`define RQ_DATA     dut.conv_rq_data
`define ACTA_WE     dut.act_a_we
`define ACTA_ADDR   dut.act_a_addr
`define ACTA_WDATA  dut.act_a_wdata
`define ACTB_WE     dut.act_b_we
`define ACTB_ADDR   dut.act_b_addr
`define ACTB_WDATA  dut.act_b_wdata

    localparam int STAGE_ELEMS [4] = '{A1_ELEMS, P1_ELEMS, A2_ELEMS, P2_ELEMS};
    int stage_errors [4];
    int stage_writes [4];   // elements (bytes) seen so far

    function automatic logic [7:0] gold(input int n, input int i);
        if (i >= STAGE_ELEMS[n]) return 8'hxx;
        case (n)
            0: return gold_a1[i];
            1: return gold_p1[i];
            2: return gold_a2[i];
            default: return gold_p2[i];
        endcase
    endfunction

    // One output pixel: three channel bytes at element base, in order.
    function automatic void check_pixel(input int n, input int word,
                                        input logic [23:0] got);
        int base;
        logic [7:0] exp;
        base = word * 3;
        for (int c = 0; c < 3; c++) begin
            exp = gold(n, base + c);
            if (base != stage_writes[n] || got[8*c +: 8] !== exp) begin
                if (stage_errors[n] < 4)
                    $display("      layer %0d mismatch word=%0d lane=%0d (expected word %0d) got=%0d expected=%0d",
                             n+1, word, c, stage_writes[n]/3, got[8*c +: 8], exp);
                stage_errors[n]++;
            end
        end
        stage_writes[n] += 3;
    endfunction

    always @(posedge clk) begin : monitor_datapath
        if (rst_n) begin
            if (`RQ_VALID && `DUT_LAYER == acc_internal_pkg::L_CONV1)
                check_pixel(0, stage_writes[0] / 3, {`RQ_DATA[2], `RQ_DATA[1], `RQ_DATA[0]});
            if (`ACTB_WE && `DUT_LAYER == acc_internal_pkg::L_CONV1)
                check_pixel(1, int'(`ACTB_ADDR), `ACTB_WDATA);
            if (`ACTA_WE && `DUT_LAYER == acc_internal_pkg::L_CONV2)
                check_pixel(2, int'(`ACTA_ADDR), `ACTA_WDATA);
            if (`ACTB_WE && `DUT_LAYER == acc_internal_pkg::L_CONV2)
                check_pixel(3, int'(`ACTB_ADDR), `ACTB_WDATA);
        end
    end

    task automatic load_vector(input string name);
        string d;
        begin
            d = {cur_root, "/", name};
            xmem.load(d);
            $readmemh({d, "/golden_a1.hex"}, gold_a1);
            $readmemh({d, "/golden_p1.hex"}, gold_p1);
            $readmemh({d, "/golden_a2.hex"}, gold_a2);
            $readmemh({d, "/golden_p2.hex"}, gold_p2);
            $readmemh({d, "/expected.hex"},  gold_res);
        end
    endtask

    function automatic void report(input string what, input int errs);
        total_checks++;
        total_errors += errs;
        if (errs == 0) $display("  ok   %s", what);
        else           $display("  FAIL %s (%0d errors)", what, errs);
    endfunction

    // ----- debug-port reads (one cycle latency) -----------------------------
    task automatic dbg_read(input mem_sel_e sel, input int addr,
                            output logic [31:0] data);
        begin
            @(negedge clk);
            acc_dbg.sel  = sel;
            acc_dbg.addr = 11'(addr);
            @(negedge clk);
            data = acc_dbg.rdata;
        end
    endtask

    // Compare n entries of an internal memory against golden data.
    task automatic cmp_mem(input mem_sel_e sel, input int n, input int which,
                           output int errs);
        logic [31:0] got, exp;
        begin
            errs = 0;
            for (int i = 0; i < n; i++) begin
                dbg_read(sel, i, got);
                exp = (which == 0) ? gold_res[i] : {24'd0, gold(which - 1, i)};
                if (got !== exp) begin
                    if (errs < 4)
                        $display("      mismatch idx %0d: got %08h expected %08h",
                                 i, got, exp);
                    errs++;
                end
            end
        end
    endtask

    // Layer n = 1..4 (a1, p1, a2, p2), as in +bringup. a1 and p1 are only
    // checked as they stream; a2 and p2 are read back through the debug port.
    task automatic check_layer(input int n, output int errs);
        case (n)
            1, 2: errs = stage_errors[n-1] + (stage_writes[n-1] == STAGE_ELEMS[n-1] ? 0 : 1);
            3: cmp_mem(MEM_ACT_A, A2_ELEMS, 3, errs);
            default: cmp_mem(MEM_ACT_B, P2_ELEMS, 4, errs);
        endcase
    endtask

    task automatic check_res(output int errs);
        cmp_mem(MEM_RES, RES_MAGIC + 1, 0, errs);
    endtask

    // Back-to-back debug reads: a new (sel, addr) every cycle, each result
    // collected one cycle later while the next request is already driven.
    task automatic dbg_burst(input mem_sel_e sel [], input int addr [],
                             output logic [31:0] data []);
        begin
            data = new [sel.size()];
            @(negedge clk);
            for (int k = 0; k <= sel.size(); k++) begin
                if (k < sel.size()) begin
                    acc_dbg.sel  = sel[k];
                    acc_dbg.addr = 11'(addr[k]);
                end
                @(negedge clk);
                if (k < sel.size()) data[k] = acc_dbg.rdata;
            end
        end
    endtask

    // Busy cycles in which the (test-only) stall input was high. It only
    // blocks new source reads, so it costs cycles during RUN only.
    int stall_cycles;
    initial stall_cycles = 0;
    always @(posedge clk) if (rst_n && `CONV_STALL && dut_busy) stall_cycles++;

    // ----- per-phase cycle log ----------------------------------------------
    // A phase changes whenever the controller's layer or the conv engine's
    // state changes; dut_cycles counts busy cycles from activate.
    bit           show_phases;
    string        phase_names [$];
    int           phase_start [$];
    string        cur_phase;

    function automatic string phase_name();
        if (!dut_busy) return "idle";
        case (`DUT_LAYER)
            acc_internal_pkg::L_CONV1, acc_internal_pkg::L_CONV2: begin
                string l;
                l = `DUT_LAYER == acc_internal_pkg::L_CONV1 ? "conv1" : "conv2";
                case (`CONV.state_q)
                    `CONV.S_LOAD: return {l, " weights"};
                    `CONV.S_RUN:  return {l, " stream+pool"};
                    `CONV.S_COPY: return {l, " p2 copy"};
                    default:      return {l, " handoff"};
                endcase
            end
            acc_internal_pkg::L_FC: return "fc + argmax";
            default:                return "setup / magic";
        endcase
    endfunction

    always @(posedge clk) begin
        string p;
        if (rst_n) begin
            p = phase_name();
            if (p != cur_phase) begin
                if (p != "idle") begin
                    phase_names.push_back(p);
                    phase_start.push_back(int'(dut_cycles));
                end
                cur_phase = p;
            end
        end
    end

    // readiness checks for parallelizing weight and image pixel loading for Conv1 
    // and prefetching Conv2 weights during Conv1 streaming
    always @(posedge clk) begin
        if (rst_n && !`CONV.start_i && `CONV.arr_valid) begin
            if (`CONV.conv2_i) begin
                assert (`CONV.c2_weights_ready_q)
                    else $fatal(1, "Conv2 issued before weights ready");
            end else begin
                assert (`CONV.c1_weights_ready_q)
                    else $fatal(1, "Conv1 issued before weights ready");
            end
        end
    end

    // Check external-port ownership and the actual FC work per job.
    int fc_weight_reads, fc_issues, fc_writes;
    always @(posedge clk) begin
        if (!rst_n || `FC.prefetch_start_i) begin
            fc_weight_reads = 0;
            fc_issues = 0;
            fc_writes = 0;
        end else begin
            if (`FC.pf_issue) begin
                assert (!dut.conv_wgt_busy &&
                        int'(xmem_if.wgt_addr) == WGT_FC_BASE + fc_weight_reads)
                    else $fatal(1, "FC prefetch lost WGT ownership/order");
                fc_weight_reads++;
            end
            if (`CONV.done_o && !`CONV.conv2_i)
                assert (dut.fc_weights_ready && fc_weight_reads == FC_W_COUNT)
                    else $fatal(1, "FC prefetch was not hidden inside Conv1");
            if (`FC.start_i)
                assert (dut.fc_weights_ready && fc_weight_reads == FC_W_COUNT)
                    else $fatal(1, "FC started before prefetch completed");
            if (`FC.issuing) fc_issues++;
            if (`FC.res_we_o) fc_writes++;
            if (`FC.done_o)
                assert (fc_issues == 32 && fc_writes == FC_O + 1)
                    else $fatal(1, "FC issue/write counts: %0d/%0d", fc_issues, fc_writes);
        end
    end

    task automatic print_phases(input int total);
        if (show_phases) begin
            for (int i = 0; i < phase_names.size(); i++) begin
                int stop;
                stop = (i + 1 < phase_names.size()) ? phase_start[i+1] : total;
                $display("        %-20s %6d cycles", phase_names[i], stop - phase_start[i]);
            end
        end
    endtask

    // ----- CSR handshake ----------------------------------------------------
    task automatic do_reset();
        begin
            csr_if.activate        = 1'b0;
            csr_if.memory_location = '0;
            csr_if.length          = '0;
            acc_dbg.sel            = MEM_RES;
            acc_dbg.addr           = '0;
            rst_n = 1'b0;
            repeat (4) @(posedge clk);
            @(negedge clk);
            rst_n = 1'b1;
        end
    endtask

    // At the next negedge: clear the per-job stream checks and phase log,
    // drive the CSR fields and raise activate.
    task automatic start_job(input logic [31:0] loc, input logic [31:0] len);
        @(negedge clk);
        for (int i = 0; i < 4; i++) begin stage_errors[i] = 0; stage_writes[i] = 0; end
        phase_names.delete();
        phase_start.delete();
        csr_if.memory_location = loc;
        csr_if.length          = len;
        csr_if.activate        = 1'b1;
    endtask

    // Raise activate, wait for done, check done is a held level, drop
    // activate, check done clears. Returns handshake errors in herrs.
    task automatic run_job(input logic [31:0] loc, input logic [31:0] len,
                           output int cycles, output logic err, output int herrs);
        int guard;
        begin
            herrs  = 0;
            cycles = 0;
            guard  = 0;
            start_job(loc, len);
            while (!csr_if.done && guard < 2_000_000) begin
                @(posedge clk); cycles++; guard++;
            end
            if (!csr_if.done) begin
                $display("      job never asserted done");
                herrs++;
            end
            err = csr_if.error;
            if (!err && csr_if.done) begin
                for (int i=0; i<4; i++) herrs += stage_errors[i];
                if (stage_writes != STAGE_ELEMS) begin
                    $display("      incomplete layer write counts: %0d %0d %0d %0d",
                             stage_writes[0],stage_writes[1],stage_writes[2],stage_writes[3]);
                    herrs++;
                end
            end

            // done is a level that holds, and the job does not restart, while
            // activate stays high
            repeat (20) @(posedge clk);
            if (!csr_if.done) begin
                $display("      done did not hold while activate was high");
                herrs++;
            end
            if (dut_busy) begin
                $display("      accelerator restarted while activate stayed high");
                herrs++;
            end

            @(negedge clk);
            csr_if.activate = 1'b0;
            guard = 0;
            while (csr_if.done && guard < 1000) begin
                @(posedge clk); guard++;
            end
            if (csr_if.done) begin
                $display("      done did not clear after activate dropped");
                herrs++;
            end
        end
    endtask

    // ----- one vector, end to end -------------------------------------------
    task automatic check_vector(input string name, input logic [31:0] offset);
        int cyc, herrs, e;
        logic err;
        begin
            load_vector(name);
            run_job(offset, IMG_PIXELS, cyc, err, herrs);
            if (err) begin
                $display("      raised error unexpectedly");
                herrs++;
            end
            if (bringup != 0) check_layer(bringup, e);
            else              check_res(e);
            report($sformatf("%-10s %s  %6d cycles", name,
                             bringup != 0 ? $sformatf("layer %0d", bringup)
                                          : "result ",
                             cyc), herrs + e);
            print_phases(cyc);
        end
    endtask

    // A job that must fail its configuration check: error and done, and the
    // MAGIC word cleared so the failed job never looks successful.
    task automatic expect_error_job(input string what, input logic [31:0] loc,
                                    input logic [31:0] len);
        int cyc, herrs;
        logic err;
        logic [31:0] magic;
        run_job(loc, len, cyc, err, herrs);
        dbg_read(MEM_RES, RES_MAGIC, magic);
        report(what, herrs + (err ? 0 : 1) + (magic == 32'd0 ? 0 : 1));
    endtask

    // -----------------------------------------------------------------------
    initial begin
        int cyc, herrs, e, e2;
        logic err;
        logic [31:0] word;

        if (!$value$plusargs("vectors=%s", vec_root)) begin
            $display("tb_team: pass +vectors=<course tb/vectors dir>");
            $fatal(1);
        end
        if (!$value$plusargs("bringup=%d", bringup)) bringup = 0;
        if (!$value$plusargs("team_vectors=%s", team_root)) team_root = "";
        cur_root    = vec_root;
        show_phases = $test$plusargs("phases");

        $display("=== tb_team  (cnn_ext_mem REGISTERED_READ=%0d, %s%s) ===", SYNC,
                 bringup != 0 ? $sformatf("bring-up: layer %0d", bringup)
                              : "full checks",
                 STALL_SEED != 0 ? $sformatf(", stalls seed %0d", STALL_SEED) : "");
        do_reset();

        // ---- waveform / single-vector mode --------------------------------
        begin
            string only, wave;
            int    only_offset;
            if ($value$plusargs("only=%s", only)) begin
                if ($value$plusargs("trace=%s", wave)) begin
                    $dumpfile(wave);
                    $dumpvars(0, tb_team);
                end
                if (!$value$plusargs("offset=%d", only_offset)) only_offset = 0;
                check_vector(only, only_offset);
                repeat (5) @(posedge clk);
                // one debug read of each memory, for the waveform
                dbg_read(MEM_ACT_A, 4, word);
                dbg_read(MEM_ACT_B, 5, word);
                dbg_read(MEM_RES, RES_ARGMAX, word);
                $dumpflush;
                if (total_errors == 0) $display("TB_TEAM PASS (%0d checks)", total_checks);
                else $fatal(1, "TB_TEAM FAIL (%0d errors)", total_errors);
                $finish;
            end
        end

        // ---- 1. every vector ---------------------------------------------
        check_vector("v0_box",    32'h000);
        check_vector("v1_ramp",   32'h000);
        check_vector("v2_random", 32'h000);
        check_vector("v3_zeros",  32'h000);
        check_vector("v4_ones",   32'h000);
        check_vector("v5_offset", 32'h400);   // second image slot

        // ---- 2. conv2 / pool2 left in ACT_A / ACT_B after a full job -------
        if (bringup == 0) begin
            load_vector("v2_random");
            run_job(32'h000, IMG_PIXELS, cyc, err, herrs);
            check_layer(3, e);
            check_layer(4, e2);
            report("layer-by-layer: conv2 and pool2 match golden", herrs + e + e2);
        end

        // ---- 3. repeated job gives the same answer -------------------------
        load_vector("v0_box");
        run_job(32'h000, IMG_PIXELS, cyc, err, herrs);
        run_job(32'h000, IMG_PIXELS, cyc, err, e2);
        if (bringup != 0) check_layer(bringup, e);
        else              check_res(e);
        report("repeated job", herrs + e2 + e);

        // ---- 4. bad length: error + done, MAGIC cleared --------------------
        expect_error_job("bad length raises error and completes", 32'h000, 32'd123);

        // ---- 5. bad offset (our assumption: image must fit in IMG) ---------
        run_job(32'h600, IMG_PIXELS, cyc, err, herrs);
        report("offset past end of IMG raises error", herrs + (err ? 0 : 1));

        // ---- 6. error is cleared by the next good job ----------------------
        check_vector("v1_ramp", 32'h000);
        if (csr_if.error) report("error clears on next job", 1);

        // ---- 7. reset mid-job ----------------------------------------------
        load_vector("v0_box");
        start_job(32'h000, IMG_PIXELS);
        repeat (500) @(posedge clk);
        do_reset();
        e = (csr_if.done || csr_if.error || dut_busy) ? 1 : 0;
        run_job(32'h000, IMG_PIXELS, cyc, err, herrs);
        if (bringup != 0) check_layer(bringup, e2);
        else              check_res(e2);
        report("recovers from mid-job reset", e + herrs + e2);

        // Reset while fused pooling is writing p1, then verify a fresh job.
        load_vector("v2_random");
        start_job(32'h000, IMG_PIXELS);
        begin
            int guard;
            guard = 0;
            while (!`ACTB_WE && guard < 100_000) begin
                @(negedge clk); guard++;
            end
            if (!`ACTB_WE) $fatal(1,"Pooling did not start before reset test");
        end
        do_reset();
        e = (csr_if.done || csr_if.error || dut_busy || `ACTA_WE || `ACTB_WE) ? 1 : 0;
        run_job(0, IMG_PIXELS, cyc, err, herrs);
        check_layer(4, e2);
        report("recovers from reset during pooling", e + herrs + e2 + (err ? 1 : 0));

        // Abort FC prefetch's final pending read, the FC product pipeline,
        // and the first group's serialized writes. Each recovery reloads
        // changed weights, so stale buffer validity cannot pass unnoticed.
        for (int phase = 0; phase < 3; phase++) begin
            load_vector("v0_box");
            start_job(0, IMG_PIXELS);
            case (phase)
                0: wait (`FC.pf_ret_q.valid && `FC.pf_ret_q.last);
                1: wait (`FC.issuing && `FC.pix_q == 4'd8);
                2: wait (`FC.res_we_o && `FC.res_addr_o == RES_ADDR_W'(2));
            endcase
            @(negedge clk);
            do_reset();
            e = (dut.fc_weights_ready || `FC.done_o || `FC.res_we_o) ? 1 : 0;
            load_vector("v2_random");
            run_job(0, IMG_PIXELS, cyc, err, herrs);
            check_res(e2);
            report($sformatf("FC reset recovery phase %0d (changed weights)", phase),
                   e + herrs + e2 + (err ? 1 : 0));
        end

        // ---- 8. our own vectors: argmax ties, unaligned offset --------------
        if (team_root != "") begin
            cur_root = team_root;
            check_vector("fc_tie_3_7",   32'h000);   // all logits < 0, tie 3/7 -> 3
            check_vector("fc_tie_8_9",   32'h000);   // tie at the end -> 8
            check_vector("rand_off_123", 32'h123);   // any offset where the image fits
            cur_root = vec_root;
        end

        // ---- 9. bad MAGIC / bad version: error + done, MAGIC cleared -------
        load_vector("v0_box");
        xmem.par[PAR_MAGIC] = ~MAGIC;
        expect_error_job("bad MAGIC raises error and completes", 32'h000, IMG_PIXELS);

        load_vector("v0_box");
        xmem.par[PAR_VERSION] = xmem.par[PAR_VERSION] + 1;
        expect_error_job("bad version raises error and completes", 32'h000, IMG_PIXELS);

        check_vector("v3_zeros", 32'h000);
        report("error clears after bad MAGIC/version", csr_if.error ? 1 : 0);

        // ---- 10. CSR fields changed mid-job are ignored --------------------
        load_vector("v2_random");
        start_job(32'h000, IMG_PIXELS);
        repeat (300) @(posedge clk);
        @(negedge clk);
        csr_if.memory_location = 32'h400;
        csr_if.length          = 32'd5;
        begin
            int guard;
            guard = 0;
            while (!csr_if.done && guard < 100_000) begin @(posedge clk); guard++; end
            e2 = csr_if.done ? 0 : 1;
        end
        err = csr_if.error;
        @(negedge clk);
        csr_if.activate = 1'b0;
        repeat (3) @(posedge clk);
        check_res(e);
        report("CSR fields changed mid-job are ignored", e + e2 + (err ? 1 : 0));

        // ---- 11. activate pulsed for one cycle still runs the job ----------
        load_vector("v4_ones");
        start_job(32'h000, IMG_PIXELS);
        @(negedge clk);
        csr_if.activate        = 1'b0;
        begin
            int guard, seen_done;
            guard = 0; seen_done = 0;
            while ((dut_busy || guard < 2) && guard < 100_000) begin
                @(posedge clk); guard++;
                if (csr_if.done) seen_done = 1;
            end
            repeat (2) @(posedge clk);
            if (csr_if.done) seen_done = 1;
            e2 = (seen_done && !csr_if.done && !csr_if.error) ? 0 : 1;
        end
        check_res(e);
        report("one-cycle activate pulse runs one job", e + e2);

        // ---- 12. debug port over 24-bit words ------------------------------
        // After a full job: a2 in ACT_A, p2 in ACT_B words 0..15, p1 left in
        // ACT_B words 16..143. Mixed ACT_A / ACT_B / RES reads on consecutive
        // cycles, crossing word boundaries, then ACT_B aliasing above 511.
        load_vector("v2_random");
        run_job(32'h000, IMG_PIXELS, cyc, err, herrs);
        begin
            mem_sel_e    sels [];
            int          addrs [];
            logic [31:0] data [];
            logic [31:0] exp;
            int          n, errs;
            n = 3 * P2_ELEMS;
            sels = new [n]; addrs = new [n];
            for (int i = 0; i < P2_ELEMS; i++) begin
                sels[3*i]   = MEM_ACT_A; addrs[3*i]   = i;
                sels[3*i+1] = MEM_ACT_B; addrs[3*i+1] = i;
                sels[3*i+2] = MEM_RES;   addrs[3*i+2] = i % (RES_MAGIC + 1);
            end
            dbg_burst(sels, addrs, data);
            errs = 0;
            for (int k = 0; k < n; k++) begin
                case (sels[k])
                    MEM_ACT_A: exp = {24'd0, gold(2, addrs[k])};
                    MEM_ACT_B: exp = {24'd0, gold(3, addrs[k])};
                    default:   exp = gold_res[addrs[k]];
                endcase
                if (data[k] !== exp) begin
                    if (errs < 4) $display("      burst read %0d (sel %0d addr %0d): got %08h expected %08h",
                                           k, sels[k], addrs[k], data[k], exp);
                    errs++;
                end
            end
            report("debug port: back-to-back mixed reads", herrs + errs);

            // byte 512+k aliases byte k; 1023 aliases 511
            sels  = '{MEM_ACT_B, MEM_ACT_B, MEM_ACT_B, MEM_ACT_B, MEM_ACT_B, MEM_ACT_B};
            addrs = '{0, 512, 1, 513, 511, 1023};
            dbg_burst(sels, addrs, data);
            errs = (data[0] === data[1] && data[2] === data[3] && data[4] === data[5] &&
                    data[0] === {24'd0, gold_p2[0]} && data[2] === {24'd0, gold_p2[1]}) ? 0 : 1;
            if (errs) $display("      aliasing reads: %p", data);
            report("debug port: ACT_B addresses above 511 alias", errs);
        end

        $display("");
        if (STALL_SEED != 0)
            $display("stall input was high in %0d busy cycles", stall_cycles);
        if (total_errors == 0) $display("TB_TEAM PASS (%0d checks)", total_checks);
        else $fatal(1, "TB_TEAM FAIL (%0d errors across %0d checks)",
                    total_errors, total_checks);
        $finish;
    end

    initial begin
        #200_000_000;
        $display("TB_TEAM TIMEOUT");
        $fatal(1);
    end

endmodule
