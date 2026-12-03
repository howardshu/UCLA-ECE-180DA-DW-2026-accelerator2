// Fused 2x2 stride-2 max pooling for three channels, fed in raster order.
//
// Conv results arrive one output pixel at a time (all three channels
// together), row by row. A 2x2 window's four values are therefore split
// across two rows:
//
//   even row:  (x, y)   (x+1, y)    -> pair maximum kept in row_q[x/2]
//   odd row:   (x, y+1) (x+1, y+1)  -> pair maximum, combined with row_q[x/2]
//
// The horizontal pair uses one acc_pool lane per channel: write the even
// column's value, then on the odd column take max_o and clear the lane for
// the next pair. On an odd row's odd column the pooled pixel is complete and
// leaves as one 24-bit word {c2, c1, c0} at word (y/2)*(OUT_W/2) + x/2, which
// is the HWC byte layout (byte = word*3 + channel).
//
// Outputs are registered: pool_valid_o follows the completing input by one
// cycle. start_i restarts the coordinates for a new layer.

module acc_pool2x2
    import accelerator_cnn_pkg::*;
#(
    parameter int unsigned OUT_W = 24,   // conv output width  (24 or 8)
    parameter int unsigned OUT_H = 24,   // conv output height (24 or 8)
    localparam int unsigned PW   = OUT_W / 2,
    localparam int unsigned PH   = OUT_H / 2,
    localparam int unsigned AW   = $clog2(PW * PH),
    localparam int unsigned CW   = $clog2(PW)
) (
    input  logic          clk_i,
    input  logic          rst_ni,
    input  logic          start_i,

    input  logic          valid_i,
    input  act_t          d_i [3],

    output logic          pool_valid_o,
    output logic [AW-1:0] pool_word_o,
    output logic [23:0]   pool_data_o
);

    if (OUT_W % 2 != 0 || OUT_H % 2 != 0) begin : g_bad_size
        $error("acc_pool2x2: OUT_W and OUT_H must be even");
    end

    logic [4:0] x_q, y_q;
    logic       odd_col, odd_row;
    logic [CW-1:0] col;           // pooled column, x/2
    assign odd_col = x_q[0];
    assign odd_row = y_q[0];
    assign col     = x_q[CW:1];

    // Horizontal pair: one acc_pool lane per channel.
    act_t pair [3];
    act_t lane_value_unused [3];
    for (genvar c = 0; c < 3; c++) begin : g_lane
        acc_pool u_lane (
            .clk_i   (clk_i),
            .rst_ni  (rst_ni),
            .clear_i (start_i || (valid_i && odd_col)),
            .write_i (valid_i && !odd_col),
            .d_i     (d_i[c]),
            .value_o (lane_value_unused[c]),
            .max_o   (pair[c])
        );
    end

    // Even-row pair maxima, one entry per pooled column.
    act_t row_q [PW][3];

    always_ff @(posedge clk_i) begin
        if (valid_i && odd_col && !odd_row) begin
            for (int c = 0; c < 3; c++) row_q[col][c] <= pair[c];
        end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            x_q          <= '0;
            y_q          <= '0;
            pool_valid_o <= 1'b0;
            pool_word_o  <= '0;
            pool_data_o  <= '0;
        end else if (start_i) begin
            x_q          <= '0;
            y_q          <= '0;
            pool_valid_o <= 1'b0;
        end else begin
            pool_valid_o <= 1'b0;
            if (valid_i) begin
                if (odd_col && odd_row) begin
                    pool_valid_o <= 1'b1;
                    pool_word_o  <= AW'(int'(y_q[4:1]) * PW + int'(col));
                    for (int c = 0; c < 3; c++) begin
                        pool_data_o[8*c +: 8] <= (row_q[col][c] > pair[c])
                                                 ? row_q[col][c] : pair[c];
                    end
                end
                if (x_q == 5'(OUT_W - 1)) begin
                    x_q <= '0;
                    y_q <= (y_q == 5'(OUT_H - 1)) ? '0 : y_q + 1'b1;
                end else begin
                    x_q <= x_q + 1'b1;
                end
            end
        end
    end

    // verilator lint_off UNUSEDSIGNAL
    logic unused;
    assign unused = ^{lane_value_unused[0], lane_value_unused[1], lane_value_unused[2]};
    // verilator lint_on UNUSEDSIGNAL

endmodule
