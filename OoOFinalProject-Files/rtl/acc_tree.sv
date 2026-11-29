// instantiate one tree per output channel
// each tree sums 25 signed 17-bit products through 5 registered addition levels
// valid and first/last-channel flags follow the same pipeline
// bias addition and channel accumulation are handled by acc_conv_array
module acc_tree (
    input  logic clk_i,
    input  logic rst_ni,
    input  logic start_i,  // flush pipeline validity

    input  logic signed [16:0] products_i [0:24],
    input  logic               valid_i,
    input  logic               first_channel_i,
    input  logic               last_channel_i,

    output logic signed [31:0] sum_o,
    output logic               valid_o,
    output logic               first_channel_o,
    output logic               last_channel_o
);
    // 5 registered addition levels
    logic signed [17:0] s1_q [0:11]; // 12 pairs
    logic signed [16:0] tail1_q;     // leftover input 24

    logic signed [18:0] s2_q [0:5];  // 6 groups of 4
    logic signed [16:0] tail2_q;

    logic signed [19:0] s3_q [0:2];  // 3 groups of 8
    logic signed [16:0] tail3_q;

    logic signed [20:0] s4_q [0:1];  // groups of 16 and 9
    logic signed [21:0] s5_q;        // all 25 inputs summed

    logic [4:0] valid_q;
    logic [4:0] first_q;
    logic [4:0] last_q;

    always_ff @(posedge clk_i) begin
        // level 1: 25 -> 12 pair sums + 1 leftover
        for (int i = 0; i < 12; i++) begin
            s1_q[i] <=
                $signed({products_i[2*i][16], products_i[2*i]}) +
                $signed({products_i[2*i+1][16], products_i[2*i+1]});
        end
        tail1_q <= products_i[24];

        // level 2: 12 pair sums -> 6 sums; delay leftover
        for (int i = 0; i < 6; i++) begin
            s2_q[i] <= $signed({s1_q[2*i][17], s1_q[2*i]}) + $signed({s1_q[2*i+1][17], s1_q[2*i+1]});
        end
        tail2_q <= tail1_q;

        // level 3: 6 sums -> 3 sums; delay leftover
        for (int i = 0; i < 3; i++) begin
            s3_q[i] <= $signed({s2_q[2*i][18], s2_q[2*i]}) + $signed({s2_q[2*i+1][18], s2_q[2*i+1]});
        end
        tail3_q <= tail2_q;

        // level 4: combine into groups of 16 and 9 inputs.
        s4_q[0] <= $signed({s3_q[0][19], s3_q[0]}) + $signed({s3_q[1][19], s3_q[1]});
        s4_q[1] <= $signed({s3_q[2][19], s3_q[2]}) + $signed({{4{tail3_q[16]}}, tail3_q});

        // level 5: final sum of 25 inputs
        s5_q <= $signed({s4_q[0][20], s4_q[0]}) + $signed({s4_q[1][20], s4_q[1]});
    end

    // metadata follows the same five register boundaries
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni || start_i) begin
            valid_q <= '0;
            first_q <= '0;
            last_q  <= '0;
        end else begin
            valid_q <= {valid_q[3:0], valid_i};
            first_q <= {first_q[3:0], first_channel_i};
            last_q  <= {last_q[3:0], last_channel_i};
        end
    end

    assign sum_o = {{10{s5_q[21]}}, s5_q};

    assign valid_o = valid_q[4];
    assign first_channel_o = first_q[4];
    assign last_channel_o = last_q[4];
endmodule