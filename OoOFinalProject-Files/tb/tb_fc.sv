// Standalone FC tests: independent scalar golden sum, random signed weights,
// full-range biases, activation extremes, ties, gapped prefetch, early start,
// repeated jobs and reset during prefetch/compute/writeback.
module tb_fc
    import accelerator_cnn_pkg::*;
    import acc_internal_pkg::*;
#(parameter int unsigned RD_LAT = 1);
    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0, start = 0, pf_start = 0, pf_enable = 0;
    logic done, ready, res_we;
    logic [WGT_ADDR_W-1:0] wgt_addr;
    wgt_t wgt_data;
    logic [ACT_B_WADDR_W-1:0] src_addr;
    act_word_t src_data;
    logic [RES_ADDR_W-1:0] res_addr;
    logic [31:0] res_data;
    acc_t bias [FC_O];
    wgt_t weights [FC_W_COUNT];
    act_word_t pixels [16], src_pipe [RD_LAT];
    acc_t expected [FC_O];
    logic [3:0] expected_digit;
    logic gaps = 0;
    int cycles = 0, reads = 0, issues = 0, writes = 0, jobs = 0;
    logic [31:0] rng = 32'h615acced;

    acc_fc #(.RD_LAT(RD_LAT)) dut (
        .clk_i(clk), .rst_ni(rst_n), .start_i(start), .done_o(done),
        .cfg_bias_i(bias), .prefetch_start_i(pf_start),
        .prefetch_enable_i(pf_enable), .weights_ready_o(ready),
        .wgt_addr_o(wgt_addr), .wgt_rdata_i(wgt_data),
        .src_addr_o(src_addr), .src_rdata_i(src_data),
        .res_we_o(res_we), .res_addr_o(res_addr), .res_wdata_o(res_data)
    );
    assign src_data = src_pipe[RD_LAT-1];
    always @(posedge clk) begin
        wgt_data <= (int'(wgt_addr) >= WGT_FC_BASE &&
                     int'(wgt_addr) < WGT_FC_BASE + FC_W_COUNT)
                    ? weights[int'(wgt_addr) - WGT_FC_BASE] : '0;
        src_pipe[0] <= pixels[src_addr[3:0]];
        for (int d = 1; d < RD_LAT; d++) src_pipe[d] <= src_pipe[d-1];
    end
    always @(negedge clk) begin
        cycles++;
        pf_enable = !gaps || (cycles % 7 != 0 && cycles % 7 != 1);
    end

    always @(posedge clk) begin
        if (!rst_n || pf_start) begin
            reads = 0;
            issues = 0;
            writes = 0;
        end else begin
            if (dut.pf_issue) begin
                if (int'(wgt_addr) != WGT_FC_BASE + reads)
                    $fatal(1, "WGT order mismatch at byte %0d", reads);
                reads++;
            end
            if (dut.issuing) begin
                if (!ready) $fatal(1, "FC issued without complete weights");
                issues++;
            end
            if (res_we) begin
                if (int'(res_addr) != writes || writes > FC_O)
                    $fatal(1, "RES order/duplicate write: %0d expected %0d", res_addr, writes);
                if (writes < FC_O) begin
                    if (res_data !== expected[writes])
                        $fatal(1, "Logit %0d: got %h expected %h", writes, res_data, expected[writes]);
                end else if (res_data !== {28'd0, expected_digit})
                    $fatal(1, "Argmax mismatch: got %0d expected %0d", res_data, expected_digit);
                writes++;
            end
        end
    end

    function automatic logic [31:0] random_word();
        rng ^= rng << 13;
        rng ^= rng >> 17;
        rng ^= rng << 5;
        return rng;
    endfunction

    task automatic prepare(input int mode);
        for (int p = 0; p < 16; p++) begin
            pixels[p] = 24'(random_word());
            if (mode == 1) pixels[p] = '1;
            if (mode == 2) pixels[p] = '0;
        end
        for (int o = 0; o < FC_O; o++) begin
            bias[o] = acc_t'(random_word());
            if (mode == 1) bias[o] = o[0] ? 32'sh80000000 : 32'sh7fffffff;
            if (mode == 3) bias[o] = -32'sd100;
            for (int i = 0; i < FLAT; i++) begin
                weights[o*FLAT+i] = wgt_t'(random_word());
                if (mode == 1) weights[o*FLAT+i] = i[0] ? -8'sd128 : 8'sd127;
                if (mode == 3) weights[o*FLAT+i] = '0;
            end
            // Accumulate one product at a time, independently of lane packing.
            expected[o] = bias[o];
            for (int i = 0; i < FLAT; i++)
                expected[o] += acc_t'(int'(pixels[i/3][8*(i%3) +: 8]) *
                                     int'(weights[o*FLAT+i]));
        end
        expected_digit = 0;
        for (int o = 1; o < FC_O; o++)
            if (expected[o] > expected[expected_digit]) expected_digit = 4'(o);
    endtask

    task automatic reset_dut();
        @(negedge clk);
        rst_n = 0; start = 0; pf_start = 0;
        repeat (3) @(negedge clk);
        rst_n = 1;
    endtask
    task automatic launch_prefetch();
        @(negedge clk); pf_start = 1;
        @(negedge clk); pf_start = 0;
    endtask
    task automatic launch_compute();
        @(negedge clk); start = 1;
        @(negedge clk); start = 0;
    endtask
    task automatic finish_job();
        wait(done);
        @(negedge clk);
        if (reads != 480 || issues != 32 || writes != 11)
            $fatal(1, "Counts: reads=%0d issues=%0d writes=%0d", reads, issues, writes);
        repeat (3) @(negedge clk);
        if (done || res_we) $fatal(1, "Completion or writes repeated");
        jobs++;
    endtask

    initial begin
        reset_dut();
        for (int n = 0; n < 32; n++) begin
            prepare(n < 4 ? n : 0);
            gaps = n[0];
            launch_prefetch();
            if (n[1]) launch_compute(); // must wait for unfinished prefetch
            else begin wait(ready); launch_compute(); end
            finish_job();
        end
        // Abort at three distinct pipeline stages, then use changed weights.
        for (int phase = 0; phase < 3; phase++) begin
            prepare(0);
            launch_prefetch();
            if (phase == 0) wait(dut.pf_ret_q.valid && dut.pf_count_q > 100);
            else begin
                wait(ready);
                launch_compute();
                if (phase == 1) wait(issues == 8);
                else wait(writes == 2);
            end
            reset_dut();
            if (ready || done || res_we) $fatal(1, "Reset left stale FC state");
            prepare(0);
            launch_prefetch();
            launch_compute();
            finish_job();
        end
        $display("TB_FC PASS (%0d jobs, RD_LAT=%0d)", jobs, RD_LAT);
        $finish;
    end
    initial begin
        #2_000_000;
        $fatal(1, "TB_FC timeout");
    end
endmodule
