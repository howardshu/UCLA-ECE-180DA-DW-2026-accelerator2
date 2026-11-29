// Computes 3 convolution output channels with 75 multipliers and 3 pipelined reduction trees
// Accumulates input-channel slices, adds bias once, then applies arithmetic shift, ReLU, and uint8 saturation
// result_o[0:2] holds the three activations; valid_o asserts after the last channel slice
// Bias and shift must remain stable for the layer, including pipeline drain
module acc_conv_array 
    import accelerator_cnn_pkg::*;
(
    input logic clk_i,
    input logic rst_ni,
    input logic start_i,  // flush pending work for new layer

    input act_t window_i [0:4][0:4], // broadcast 5x5 activation window
    input wgt_t weights_i [0:2][0:4][0:4],

    // control signals
    input logic valid_i,
    input logic first_channel_i,
    input logic last_channel_i,

    // configuration
    input acc_t bias_i [0:2],
    input logic [4:0] shift_i,

    // 3 output-channel results
    output act_t result_o [0:2],
    output logic valid_o
);
    // 75 multipliers
    logic signed [16:0] products_q [0:2][0:24];
    always_ff @(posedge clk_i) begin
        for (int o = 0; o < 3; o++) begin
            for (int r = 0; r < 5; r++) begin
                for (int c = 0; c < 5; c++) begin
                    products_q[o][5*r + c] <= $signed({1'b0, window_i[r][c]}) * weights_i[o][r][c];
                end
            end
        end
    end

    // control signals
    logic product_valid_q, product_first_q, product_last_q;
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni || start_i) begin
            product_valid_q <= 1'b0;
            product_first_q <= 1'b0;
            product_last_q  <= 1'b0;
        end else begin
            product_valid_q <= valid_i;
            product_first_q <= first_channel_i;
            product_last_q  <= last_channel_i;
        end
    end

    // 1 reduction tree for each channel
    logic signed [31:0] tree_sum [0:2];
    logic tree_valid [0:2];
    logic tree_first [0:2];
    logic tree_last  [0:2];

    for (genvar o = 0; o < 3; o++) begin : g_tree
        acc_tree u_tree (
            .clk_i           (clk_i),
            .rst_ni          (rst_ni),
            .start_i         (start_i),

            .products_i      (products_q[o]),
            .valid_i         (product_valid_q),
            .first_channel_i (product_first_q),
            .last_channel_i  (product_last_q),

            .sum_o           (tree_sum[o]),
            .valid_o         (tree_valid[o]),
            .first_channel_o (tree_first[o]),
            .last_channel_o  (tree_last[o])
        );
    end

    acc_t accumulator_q [0:2];
    acc_t completed_sum [0:2];
    acc_t shifted_sum   [0:2];

    // validity (same for all three trees)
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni || start_i) begin
            valid_o <= 1'b0;
        end else begin
            valid_o <= tree_valid[0] && tree_last[0];
        end
    end

    for (genvar o = 0; o < 3; o++) begin : g_output
        // Include bias once, on the first input-channel contribution.
        assign completed_sum[o] =
            (tree_first[o] ? bias_i[o] : accumulator_q[o])
            + tree_sum[o];

        assign shifted_sum[o] = completed_sum[o] >>> shift_i;

        always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) begin
                accumulator_q[o] <= '0;
                result_o[o]      <= '0;
            end else if (start_i) begin
                accumulator_q[o] <= '0;
                result_o[o]      <= '0;
            end else if (tree_valid[o]) begin
                accumulator_q[o] <= completed_sum[o];

                // Publish only after the final channel contribution.
                if (tree_last[o]) begin
                    if (shifted_sum[o] < 0)
                        result_o[o] <= 8'd0;
                    else if (shifted_sum[o] > 255)
                        result_o[o] <= 8'd255;
                    else
                        result_o[o] <= shifted_sum[o][7:0];
                end
            end
        end
    end
endmodule