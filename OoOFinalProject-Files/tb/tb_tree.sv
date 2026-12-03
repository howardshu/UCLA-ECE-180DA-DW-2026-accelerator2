module tb_tree;
    timeunit 1ns;
    timeprecision 1ps;

    logic clk;
    initial clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    logic start = 0;
    logic valid_in = 0;
    logic first_in = 0;
    logic last_in = 0;

    logic signed [16:0] products [0:24];
    logic signed [31:0] sum_out;
    logic valid_out, first_out, last_out;

    acc_tree dut (
        .clk_i           (clk),
        .rst_ni          (rst_n),
        .start_i         (start),
        .products_i      (products),
        .valid_i         (valid_in),
        .first_channel_i (first_in),
        .last_channel_i  (last_in),
        .sum_o           (sum_out),
        .valid_o         (valid_out),
        .first_channel_o (first_out),
        .last_channel_o  (last_out)
    );

    // Independent reference pipeline.
    int signed expected_sum [0:4];
    bit [4:0] expected_valid = '0;
    bit [4:0] expected_first = '0;
    bit [4:0] expected_last  = '0;

    int cycle_checks = 0;
    int result_checks = 0;
    logic [31:0] rng = 32'h180da123;

    function automatic logic [31:0] random_word();
        rng = rng ^ (rng << 13);
        rng = rng ^ (rng >> 17);
        rng = rng ^ (rng << 5);
        return rng;
    endfunction

    // Patterns:
    // 0 = zeros
    // 1 = maximum positive inputs
    // 2 = minimum negative inputs
    // 3 = alternating extremes
    // 4 = one positive impulse at "lane"
    // 5 = one negative impulse at "lane"
    // 6 = distinct signed values
    // 7 = random full-range signed 17-bit values
    task automatic tick(
        input bit reset_n,
        input bit flush,
        input bit v,
        input bit first_flag,
        input bit last_flag,
        input int pattern,
        input int lane = 0
    );
        int signed reference_sum;

        @(negedge clk);
        rst_n    = reset_n;
        start    = flush;
        valid_in = v;
        first_in = first_flag;
        last_in  = last_flag;

        reference_sum = 0;
        for (int i = 0; i < 25; i++) begin
            case (pattern)
                0: products[i] = 17'sd0;
                1: products[i] = 17'sd65535;
                2: products[i] = -17'sd65536;
                3: products[i] =
                       (i % 2 == 0) ? 17'sd65535 : -17'sd65536;
                4: products[i] =
                       (i == lane) ? 17'sd65535 : 17'sd0;
                5: products[i] =
                       (i == lane) ? -17'sd65536 : 17'sd0;
                6: products[i] = 17'(i * 701 - 8500);
                default: products[i] = 17'(random_word());
            endcase

            reference_sum += int'($signed(products[i]));
        end

        // Check asynchronous reset before another rising clock edge.
        #1;
        if (!reset_n && valid_out !== 1'b0)
            $fatal(1, "Asynchronous reset failed to clear valid");

        @(posedge clk);

        if (!reset_n || flush) begin
            expected_valid = '0;
            expected_first = '0;
            expected_last  = '0;
        end else begin
            for (int i = 4; i > 0; i--)
                expected_sum[i] = expected_sum[i-1];

            expected_sum[0] = reference_sum;
            expected_valid = {expected_valid[3:0], v};
            expected_first = {expected_first[3:0], first_flag};
            expected_last  = {expected_last[3:0], last_flag};
        end

        // Wait for DUT nonblocking assignments.
        #1;
        cycle_checks++;

        if (valid_out !== expected_valid[4])
            $fatal(1,
                "Valid/timing mismatch cycle=%0d got=%b expected=%b",
                cycle_checks, valid_out, expected_valid[4]);

        if (expected_valid[4]) begin
            if (sum_out !== expected_sum[4])
                $fatal(1,
                    "Sum mismatch cycle=%0d got=%0d expected=%0d",
                    cycle_checks, sum_out, expected_sum[4]);

            if (first_out !== expected_first[4] ||
                last_out  !== expected_last[4])
                $fatal(1, "Channel flags misaligned cycle=%0d",
                       cycle_checks);

            result_checks++;
        end
    endtask

    initial begin
        if ($value$plusargs("seed=%d", rng)) begin end
        if (rng == 0) rng = 1;

        $display("=== tb_tree seed=%0d ===", rng);
        tick(0, 0, 0, 0, 0, 0);
        tick(1, 1, 0, 0, 0, 0);

        // Consecutive valid inputs: one result per cycle after fill.
        for (int p = 0; p <= 3; p++)
            tick(1, 0, 1, 1, 1, p);

        // Exercise every path, especially the unpaired input 24.
        for (int lane = 0; lane < 25; lane++) begin
            tick(1, 0, 1, 1, 0, 4, lane);
            tick(1, 0, 1, 0, 1, 5, lane);
        end

        // Conv2-style first/middle/last flags with a bubble.
        tick(1, 0, 1, 1, 0, 6);
        tick(1, 0, 0, 1, 1, 7);
        tick(1, 0, 1, 0, 0, 7);
        tick(1, 0, 1, 0, 1, 7);

        // Random values, flags, and input bubbles.
        repeat (2000) begin
            bit v, f, l;
            v = (random_word() & 3) != 0;
            f = (random_word() & 1) != 0;
            l = (random_word() & 1) != 0;
            tick(1, 0, v, f, l, 7);
        end

        // Drain and check the pending random results.
        repeat (5) tick(1, 0, 0, 0, 0, 0);

        // Flush/reset with transactions at every pipeline depth.
        for (int depth = 1; depth <= 5; depth++) begin
            repeat (depth) tick(1, 0, 1, 1, 1, 7);

            // start wins over simultaneous valid input.
            tick(1, 1, 1, 1, 1, 1);
            repeat (5) tick(1, 0, 0, 0, 0, 0);

            repeat (depth) tick(1, 0, 1, 1, 1, 7);

            // Reset wins over both start and valid.
            tick(0, 1, 1, 1, 1, 2);
            repeat (5) tick(1, 0, 0, 0, 0, 0);

            // Fresh work after reset must still compute correctly.
            tick(1, 0, 1, 1, 1, 6);
            repeat (5) tick(1, 0, 0, 0, 0, 0);
        end

        $display("TB_TREE PASS: %0d cycle checks, %0d result checks",
                 cycle_checks, result_checks);
        $finish;
    end

    initial begin
        #100_000;
        $fatal(1, "TB_TREE TIMEOUT");
    end
endmodule