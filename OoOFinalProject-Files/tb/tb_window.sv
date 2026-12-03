`timescale 1ns/1ps

// Conv1-only contract: 28x28 raster input; window[0][0] is top-left.
// start discards a simultaneous pixel. Outputs have no backpressure.
// Run: make sim-window [WINDOW_ARGS=+seed=123]
module tb_window;
    localparam int W = 28;
    localparam int H = 28;
    localparam int PIXELS = W * H;
    localparam int WINDOWS = (W-4) * (H-4);

    logic clk = 0;
    always #5 clk = ~clk;
    logic rst_n = 0, start = 0, pixel_valid = 0;
    logic [7:0] pixel = 0;
    logic [7:0] window_data [0:4][0:4];
    logic window_valid;

    acc_window dut (
        .clk_i(clk), .rst_ni(rst_n), .start_i(start),
        .pixel_valid_i(pixel_valid), .pixel_i(pixel),
        .window_o(window_data), .window_valid_o(window_valid)
    );

    // Independent reference: store accepted pixels in a flat image, then
    // index each expected patch directly. Do not mirror the DUT's buffers.
    logic [7:0] image_ref [0:PIXELS-1];
    logic [7:0] previous_window [0:4][0:4];
    bit ref_active = 0;
    bit have_snapshot = 0;
    int accepted = 0;
    int frame_windows = 0;
    int total_windows = 0;
    int cycle_checks = 0;
    int value_checks = 0;
    int completed_frames = 0;
    logic [31:0] rng = 32'h180da123;

    // Local deterministic PRNG: seed makes failures reproducible.
    function automatic logic [31:0] random_word();
        rng = rng ^ (rng << 13);
        rng = rng ^ (rng >> 17);
        rng = rng ^ (rng << 5);
        return rng;
    endfunction

    task automatic tick(input bit reset_n, begin_frame, valid,
                        input logic [7:0] data);
        bit expected_valid, accepts;
        int y, x;
        logic [7:0] expected;
        @(negedge clk);
        rst_n = reset_n;
        start = begin_frame;
        pixel_valid = valid;
        pixel = data;

        expected_valid = 0;
        accepts = reset_n && !begin_frame && ref_active && valid;
        y = 0;
        x = 0;
        if (!reset_n) begin
            ref_active = 0;
            accepted = 0;
            frame_windows = 0;
        end else if (begin_frame) begin
            ref_active = 1;
            accepted = 0;
            frame_windows = 0;
        end else if (accepts) begin
            y = accepted / W;
            x = accepted % W;
            image_ref[accepted] = data;
            expected_valid = (y >= 4 && x >= 4);
            accepted++;
            if (accepted == PIXELS) ref_active = 0;
        end

        // Sample after nonblocking assignments have updated window and valid.
        @(posedge clk); #1;
        cycle_checks++;
        if (window_valid !== expected_valid)
            $fatal(1, "valid mismatch cycle=%0d accepted=%0d y=%0d x=%0d got=%b expected=%b",
                   cycle_checks, accepted, y, x, window_valid, expected_valid);

        if (expected_valid) begin
            if (frame_windows == 0 && accepted != 117)
                $fatal(1, "First window must follow accepted pixel 117");
            for (int r = 0; r < 5; r++) begin
                for (int c = 0; c < 5; c++) begin
                    expected = image_ref[(y-4+r)*W + x-4+c];
                    if (window_data[r][c] !== expected)
                        $fatal(1, "window mismatch cycle=%0d bottom_right=(%0d,%0d) tap=(%0d,%0d) got=%02h expected=%02h",
                               cycle_checks, y, x, r, c, window_data[r][c], expected);
                    value_checks++;
                end
            end
            frame_windows++;
            total_windows++;
        end

        // Even invalid windows must hold when no pixel is accepted.
        if (have_snapshot && !accepts) begin
            for (int r = 0; r < 5; r++)
                for (int c = 0; c < 5; c++)
                    if (window_data[r][c] !== previous_window[r][c])
                        $fatal(1, "Window changed without accepted input at cycle=%0d", cycle_checks);
        end
        for (int r = 0; r < 5; r++)
            for (int c = 0; c < 5; c++)
                previous_window[r][c] = window_data[r][c];
        have_snapshot = 1;
    endtask

    task automatic begin_image;
        // Simultaneous valid deliberately checks that start wins.
        tick(1, 1, 1, 8'hee);
    endtask

    task automatic send_pixels(input int count, pattern, input bit stalls);
        logic [7:0] data;
        int idx;
        for (int i = 0; i < count; i++) begin
            idx = accepted;
            if (stalls) begin
                // Directed gaps at first-window and row boundaries, plus
                // random gaps. Input data changes while invalid.
                if (idx == 116 || idx % W == 0 || idx % W == W-1)
                    repeat (3) tick(1, 0, 0, 8'(random_word()));
                if ((random_word() & 3) == 0)
                    repeat (2) tick(1, 0, 0, 8'(random_word()));
            end
            case (pattern)
                0: data = 8'(idx);              // coordinate ramp
                1: data = 8'(random_word());    // asymmetric random image
                2: data = 8'h00;
                3: data = 8'hff;
                default: data = ((idx/W + idx%W) % 2 == 0) ? 8'hff : 8'h00;
            endcase
            tick(1, 0, 1, data);
        end
    endtask

    task automatic finish_image(input string name);
        if (accepted != PIXELS || frame_windows != WINDOWS || ref_active)
            $fatal(1, "%s: accepted=%0d windows=%0d expected 784/576",
                   name, accepted, frame_windows);
        // Extra valid inputs after completion must be ignored.
        repeat (5) tick(1, 0, 1, 8'(random_word()));
        tick(1, 0, 0, 0);
        if (frame_windows != WINDOWS)
            $fatal(1, "%s: extra windows after completion", name);
        completed_frames++;
        $display("  PASS %s: 784 pixels, 576 windows", name);
    endtask

    initial begin
        if ($value$plusargs("seed=%d", rng)) begin end
        if (rng == 0) rng = 1;
        $display("=== tb_window seed=%0d ===", rng);
        tick(0, 0, 0, 0);
        tick(1, 0, 1, 8'hff); // input before start must be ignored

        begin_image();
        send_pixels(PIXELS, 0, 0);
        finish_image("continuous ramp");

        begin_image();
        send_pixels(PIXELS, 1, 1);
        finish_image("random pixels with stalls");

        // Consecutive frames without reset, including both uint8 extremes.
        for (int p = 2; p <= 4; p++) begin
            begin_image();
            send_pixels(PIXELS, p, 0);
            finish_image($sformatf("pattern %0d without reset", p));
        end

        // Restart before initial fill, and after valid windows have appeared.
        begin_image();
        send_pixels(60, 1, 1);
        begin_image();
        send_pixels(200, 1, 1);
        begin_image();
        send_pixels(PIXELS, 1, 1);
        finish_image("restart during partial image");

        begin_image();
        send_pixels(200, 1, 0); // leaves window_valid high
        @(negedge clk); #2;
        rst_n = 0;
        #1;
        if (window_valid !== 1'b0)
            $fatal(1, "Asynchronous reset did not clear window_valid");
        tick(0, 1, 1, 8'hff); // reset must win over start/valid
        tick(1, 0, 1, 8'hff); // reset must leave module inactive
        begin_image();
        send_pixels(PIXELS, 1, 1);
        finish_image("asynchronous reset recovery");

        $display("TB_WINDOW PASS: %0d complete frames, %0d checked windows, %0d tap comparisons, %0d cycle checks",
                 completed_frames, total_windows, value_checks, cycle_checks);
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "TB_WINDOW TIMEOUT");
    end
endmodule
