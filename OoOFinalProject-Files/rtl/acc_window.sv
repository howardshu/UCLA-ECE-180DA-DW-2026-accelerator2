// generate 5x5 window to send to PEs
// Conv1: DATA_W=8, 28x28. Conv2: DATA_W=24 (three packed channels), 12x12.
module acc_window #(
    parameter int unsigned DATA_W = 8,
    parameter int unsigned IMG_W  = 28,
    parameter int unsigned IMG_H  = 28
) (
    input  logic                  clk_i,
    input  logic                  rst_ni,
    input  logic                  start_i,
    input  logic                  pixel_valid_i,
    input  logic [DATA_W-1:0]     pixel_i,

    output logic [DATA_W-1:0]     window_o [0:4][0:4],
    output logic                  window_valid_o
);
    if (IMG_W < 5 || IMG_H < 5 || IMG_W > 32 || IMG_H > 32) begin : g_bad_size
        $error("acc_window: IMG_W and IMG_H must be 5..32");
    end

    // index 0 holds the newest value; index IMG_W-1 holds the oldest.
    logic [DATA_W-1:0] buffer_q [0:3][0:IMG_W-1];

    logic [4:0] x_q, y_q;
    logic active_q;
    logic advance;

    assign advance = active_q && pixel_valid_i && !start_i;

    // row delay buffers and window registers
    // contents need no reset: validity hides stale data during refill
    always_ff @(posedge clk_i) begin
        if (rst_ni && advance) begin

            // shift delay buffers
            for (int r = 0; r < 4; r++) begin
                for (int c = 0; c < IMG_W-1; c++)
                    buffer_q[r][c+1] <= buffer_q[r][c];

                if (r > 0)
                    buffer_q[r][0] <= buffer_q[r-1][IMG_W-1];
            end
            buffer_q[0][0] <= pixel_i;

            // shift window register rows
            for (int r = 0; r < 5; r++) begin
                for (int c = 0; c < 4; c++)
                    window_o[r][c] <= window_o[r][c+1];
            end

            // insert new rightmost column
            for (int r = 0; r < 4; r++)
                window_o[r][4] <= buffer_q[3-r][IMG_W-1];
            window_o[4][4] <= pixel_i;
        end
    end




    // x_q, y_q describe next pixel being accepted
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            x_q            <= '0;
            y_q            <= '0;
            active_q       <= 1'b0;
            window_valid_o <= 1'b0;
        end else if (start_i) begin
            x_q            <= '0;
            y_q            <= '0;
            active_q       <= 1'b1;
            window_valid_o <= 1'b0;
        end else begin
            window_valid_o <= 1'b0;

            if (advance) begin
                window_valid_o <= (y_q >= 4) && (x_q >= 4);

                if (x_q == 5'(IMG_W-1)) begin
                    x_q <= '0;

                    if (y_q == 5'(IMG_H-1))
                        active_q <= 1'b0;
                    else
                        y_q <= y_q + 1'b1;
                end else begin
                    x_q <= x_q + 1'b1;
                end
            end
        end
    end
endmodule
