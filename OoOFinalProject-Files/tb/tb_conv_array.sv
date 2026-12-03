`timescale 1ns/1ps
module tb_conv_array;
    import accelerator_cnn_pkg::*;

    // instantiation
    logic clk = 0;
    always #5 clk = ~clk;

    logic rst_n = 0;
    logic start = 0;

    act_t window  [0:4][0:4];
    wgt_t weights [0:2][0:4][0:4];
    acc_t bias    [0:2];
    logic [4:0] shift = 0;

    logic valid_in = 0;
    logic first_channel = 0;
    logic last_channel = 0;

    act_t result [0:2];
    logic valid_out;

    acc_conv_array dut (
        .clk_i           (clk),
        .rst_ni          (rst_n),
        .start_i         (start),

        .window_i        (window),
        .weights_i       (weights),

        .valid_i         (valid_in),
        .first_channel_i (first_channel),
        .last_channel_i  (last_channel),

        .bias_i          (bias),
        .shift_i         (shift),

        .result_o        (result),
        .valid_o         (valid_out)
    );

    // reference arithmetic
    acc_t sw_acc [0:2];
    act_t sw_result [0:2];
    bit   sw_result_valid;

    task automatic update_reference;
        acc_t slice_sum;
        acc_t shifted;

        sw_result_valid = 1'b0;

        if (!rst_n || start) begin
            for (int o = 0; o < 3; o++) begin
                sw_acc[o]    = '0;
                sw_result[o] = '0;
            end
        end else if (valid_in) begin
            for (int o = 0; o < 3; o++) begin
                slice_sum = '0;

                for (int r = 0; r < 5; r++) begin
                    for (int c = 0; c < 5; c++) begin
                        slice_sum += int'($unsigned(window[r][c])) * int'($signed(weights[o][r][c]));
                    end
                end

                // add bias on first channel contribution
                if (first_channel)
                    sw_acc[o] = bias[o] + slice_sum;
                else
                    sw_acc[o] = sw_acc[o] + slice_sum;

                // requantize after final channel contribution.
                if (last_channel) begin
                    shifted = sw_acc[o] >>> shift;

                    if (shifted < 0)
                        sw_result[o] = 8'd0;
                    else if (shifted > 255)
                        sw_result[o] = 8'd255;
                    else
                        sw_result[o] = shifted[7:0];
                end
            end

            sw_result_valid = last_channel;
        end
    endtask

    // expected-output queue: store a copy of each expected result and its required output cycle
    // Product register + five tree stages + output register: an input sampled at edge n produces its result after edge n+6
    localparam int OUTPUT_DELAY = 6;

    typedef struct {
        int   due_cycle;
        act_t result [0:2];
    } expected_t;

    expected_t expected_q [$]; // queue

    int cycle = 0;
    int checked_outputs = 0;


    // output monitor: calculate expected results and check the DUT
    always @(posedge clk or negedge rst_n) begin : monitor
        expected_t item;
        bit output_due;

        if (!rst_n) begin
            cycle = 0;
            expected_q.delete();
            update_reference();
        end else begin
            cycle++;
            update_reference();

            if (start) begin // new layer discards unfinished transactions
                expected_q.delete();
            end else if (sw_result_valid) begin
                item.due_cycle = cycle + OUTPUT_DELAY;
                for (int o = 0; o < 3; o++)
                    item.result[o] = sw_result[o];
                expected_q.push_back(item);
            end

            #1; // delay to ensure sampling after DUT register updates

            if (!rst_n || start) begin
                if (valid_out !== 1'b0)
                    $fatal(1, "Output valid during reset/start");
            end else begin
                output_due = 0;

                if (expected_q.size() > 0) begin
                    if (expected_q[0].due_cycle < cycle)
                        $fatal(1, "Overdue expected output at cycle %0d", cycle);
                    output_due = (expected_q[0].due_cycle == cycle);
                end

                // flags missing outputs and unexpected/early/late outputs.
                if (valid_out !== output_due)
                    $fatal(1, "Valid mismatch cycle=%0d got=%b expected=%b", cycle, valid_out, output_due);

                if (output_due) begin
                    item = expected_q[0];
                    for (int o = 0; o < 3; o++) begin
                        if (result[o] !== item.result[o])
                            $fatal(1, "Result mismatch cycle=%0d channel=%0d got=%0d expected=%0d", cycle, o, result[o], item.result[o]);
                    end
                    item = expected_q.pop_front();
                    checked_outputs++;
                end
            end
        end
    end


    // send one input-channel slice
    task automatic send_slice(
        input act_t next_window  [0:4][0:4],
        input wgt_t next_weights [0:2][0:4][0:4],
        input bit   first_flag,
        input bit   last_flag
    );
        @(negedge clk); // drive on a falling edge, giving inputs half a cycle to settle
        window = next_window;
        weights = next_weights;
        first_channel = first_flag;
        last_channel = last_flag;
        valid_in = 1'b1;
    endtask

    // insert input bubbles so no new slice accepted while existing pipeline work continues
    task automatic bubble(input int cycles = 1);
        repeat (cycles) begin
            @(negedge clk);
            valid_in = 1'b0;
            first_channel = 1'b0;
            last_channel  = 1'b0;
        end
    endtask

    // start a new layer
    task automatic start_layer(
        input acc_t next_bias [0:2],
        input logic [4:0] next_shift
    );
        @(negedge clk);
        bias = next_bias;
        shift = next_shift;
        start = 1'b1;
        valid_in = 1'b0;
        first_channel = 1'b0;
        last_channel = 1'b0;

        @(negedge clk);
        start = 1'b0;
    endtask

    // reset DUT; monitor also clears its queue and reference state during reset
    task automatic reset_dut;
        @(negedge clk);
        rst_n = 1'b0;
        start = 1'b0;
        valid_in = 1'b0;
        first_channel = 1'b0;
        last_channel  = 1'b0;

        repeat (2) @(negedge clk);
        rst_n = 1'b1;
    endtask

    // drain pending results
    task automatic drain_pipeline;
        bubble(OUTPUT_DELAY + 2);

        @(posedge clk);
        #2; // Let this edge's monitor finish first.

        if (expected_q.size() != 0)
            $fatal(1, "Pipeline did not drain: %0d outputs pending", expected_q.size());
    endtask

    // watchdog
    initial begin
        #1_000_000;
        $fatal(1, "TB_CONV_ARRAY TIMEOUT");
    end


    // TEST CASES
    act_t test_window [0:4][0:4];
    wgt_t test_weights [0:2][0:4][0:4];
    acc_t test_bias [0:2];

    logic [31:0] rng = 32'h180da123;

    // Deterministic random generator; override with +seed=123.
    function automatic logic [31:0] random_word();
        rng = rng ^ (rng << 13);
        rng = rng ^ (rng >> 17);
        rng = rng ^ (rng << 5);
        return rng;
    endfunction


    // Fill a slice with one activation value and three distinct filter weights.
    task automatic fill_constant(input int a, w0, w1, w2);
        for (int r = 0; r < 5; r++) begin
            for (int c = 0; c < 5; c++) begin
                test_window[r][c] = 8'(a);
                test_weights[0][r][c] = 8'(w0);
                test_weights[1][r][c] = 8'(w1);
                test_weights[2][r][c] = 8'(w2);
            end
        end
    endtask


    // Moderate weights prevent every random result from saturating.
    task automatic randomize_slice;
        for (int r = 0; r < 5; r++) begin
            for (int c = 0; c < 5; c++) begin
                test_window[r][c] = 8'(random_word());
                for (int o = 0; o < 3; o++)
                    test_weights[o][r][c] = 8'(int'(random_word() & 32'hf) - 8);
            end
        end
    endtask


    // Drain and require an explicit number of successfully checked outputs.
    task automatic finish_batch(
        input string name,
        input int before_count,
        input int expected_count
    );
        drain_pipeline();

        if (checked_outputs - before_count != expected_count)
            $fatal(1, "%s: checked %0d outputs, expected %0d", name, checked_outputs - before_count, expected_count);

        $display("  PASS %s (%0d output vectors)", name, expected_count);
    endtask


    initial begin : tests
        int before_count;
        int gap;

        if ($value$plusargs("seed=%d", rng)) begin end
        if (rng == 0) rng = 1;

        $display("=== tb_conv_array seed=%0d ===", rng);

        fill_constant(0, 0, 0, 0);
        foreach (test_bias[o]) test_bias[o] = 0;
        reset_dut();

        // Distinct filters, unsigned activations, negative weights, saturation.
        start_layer(test_bias, 0);
        before_count = checked_outputs;

        fill_constant(1, 1, 2, -1);
        send_slice(test_window, test_weights, 1, 1); // 25, 50, 0

        fill_constant(255, 127, -128, 1);
        send_slice(test_window, test_weights, 1, 1);

        fill_constant(128, -1, 1, 0);
        send_slice(test_window, test_weights, 1, 1);

        finish_batch("Conv1 signedness and extremes", before_count, 3);


        // Zero products isolate bias and the output-clamp boundaries.
        test_bias[0] = -1;
        test_bias[1] = 255;
        test_bias[2] = 256;

        start_layer(test_bias, 0);
        before_count = checked_outputs;

        fill_constant(0, 1, -1, 127);
        send_slice(test_window, test_weights, 1, 1);

        finish_batch("ReLU and saturation boundaries", before_count, 1);


        // Odd positive sums check truncation rather than rounding.
        test_bias[0] = 0;
        test_bias[1] = 7;
        test_bias[2] = 511;

        start_layer(test_bias, 1);
        before_count = checked_outputs;

        send_slice(test_window, test_weights, 1, 1); // 0, 3, 255

        finish_batch("right shift without rounding", before_count, 1);


        // Contributions cancel: clamping before the final channel would fail.
        test_bias[0] = 11;
        test_bias[1] = 22;
        test_bias[2] = 33;

        start_layer(test_bias, 0);
        before_count = checked_outputs;

        fill_constant(20, 1, 2, -1);
        send_slice(test_window, test_weights, 1, 0);

        bubble(2);

        fill_constant(20, -1, -2, 1);
        send_slice(test_window, test_weights, 0, 0);

        fill_constant(0, 0, 0, 0);
        send_slice(test_window, test_weights, 0, 1); // 11, 22, 33

        // Another spatial position immediately afterward.
        // All products are zero, so bias must appear exactly once.
        send_slice(test_window, test_weights, 1, 0);
        send_slice(test_window, test_weights, 0, 0);
        send_slice(test_window, test_weights, 0, 1);

        finish_batch("Conv2 cancellation and bias once", before_count, 2);


        // Exercise every tap, including the reduction tree's leftover path.
        foreach (test_bias[o]) test_bias[o] = 0;

        start_layer(test_bias, 0);
        before_count = checked_outputs;

        for (int tap = 0; tap < 25; tap++) begin
            fill_constant(0, 0, 0, 0);

            for (int r = 0; r < 5; r++)
                for (int c = 0; c < 5; c++)
                    test_window[r][c] = 8'(r*5+c+1);

            test_weights[0][tap/5][tap%5] = 1;
            test_weights[1][tap/5][tap%5] = 2;
            test_weights[2][tap/5][tap%5] = 3;

            send_slice(test_window, test_weights, 1, 1);
        end

        finish_batch("all 25 taps at full throughput", before_count, 25);


        // Random Conv1 transactions with zero, one, or two input bubbles.
        test_bias[0] = 1000;
        test_bias[1] = 2000;
        test_bias[2] = 3000;

        start_layer(test_bias, 6);
        before_count = checked_outputs;

        repeat (100) begin
            randomize_slice();
            send_slice(test_window, test_weights, 1, 1);

            gap = int'(random_word() % 3);
            bubble(gap);
        end

        finish_batch("random Conv1", before_count, 100);


        // Random Conv2 transactions maintain first/middle/last ordering.
        before_count = checked_outputs;

        repeat (100) begin
            for (int ch = 0; ch < 3; ch++) begin
                randomize_slice();
                send_slice(test_window, test_weights, ch == 0, ch == 2);

                gap = int'(random_word() % 3);
                bubble(gap);
            end
        end

        finish_batch("random Conv2", before_count, 100);


        // Start/reset must discard transactions at every in-flight depth.
        for (int depth = 1; depth <= OUTPUT_DELAY; depth++) begin
            before_count = checked_outputs;

            repeat (depth) begin
                randomize_slice();
                send_slice(test_window, test_weights, 1, 1);
            end

            start_layer(test_bias, 6);
            finish_batch("start flush", before_count, 0);

            before_count = checked_outputs;

            repeat (depth) begin
                randomize_slice();
                send_slice(test_window, test_weights, 1, 1);
            end

            reset_dut();
            finish_batch("reset flush", before_count, 0);
        end


        // An unfinished Conv2 accumulation must not contaminate a new layer.
        randomize_slice();
        send_slice(test_window, test_weights, 1, 0);
        drain_pipeline();

        start_layer(test_bias, 6);
        before_count = checked_outputs;

        randomize_slice();
        send_slice(test_window, test_weights, 1, 1);

        finish_batch("recovery after partial Conv2", before_count, 1);

        $display("TB_CONV_ARRAY PASS: %0d output vectors checked", checked_outputs);
        $finish;
    end
endmodule