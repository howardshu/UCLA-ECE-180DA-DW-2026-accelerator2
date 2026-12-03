// Five FC neuron lanes, each with three multipliers and a signed accumulator.
// Pool2 supplies one packed HWC pixel per issue. Neurons 0..4 and 5..9 each
// consume 16 pixels, for 32 issue cycles. Products are registered before the
// three-product reduction and accumulation. Logits stay signed int32 (no ReLU).
//
// An independent loader prefetches all 480 WGT bytes during convolution into
// five banks of 32 x 24 bits. Bank b holds neurons b and b+5. Each request's
// destination follows the fixed one-cycle external WGT return. Only a new
// Conv1 job invalidates the banks; the later FC start preserves them.
//
// Completed groups buffer five logits, drained in neuron order through RES's
// single write port. Strict signed > preserves the lowest index on ties.
// done_o pulses after RES[10] (argmax); the controller writes RES[11] (MAGIC).
module acc_fc
    import accelerator_cnn_pkg::*;
    import acc_internal_pkg::*;
#(
    parameter int unsigned RD_LAT = 1 // activation read latency
) (
    input  logic                    clk_i,
    input  logic                    rst_ni,
    input  logic                    start_i,
    output logic                    done_o,
    input  acc_t                    cfg_bias_i [FC_O],

    input  logic                    prefetch_start_i,
    input  logic                    prefetch_enable_i,
    output logic                    weights_ready_o,
    output logic [WGT_ADDR_W-1:0]   wgt_addr_o,
    input  wgt_t                    wgt_rdata_i,

    output logic [ACT_B_WADDR_W-1:0] src_addr_o,
    input  act_word_t                src_rdata_i,
    output logic                    res_we_o,
    output logic [RES_ADDR_W-1:0]    res_addr_o,
    output logic [31:0]             res_wdata_o
);
    localparam int unsigned LANES = 5;
    localparam int unsigned N_PIX = P2_H * P2_W;
    localparam int unsigned N_CH = C2_OC;

    if (RD_LAT < 1 || N_PIX != 16 || N_CH != 3 || FC_O != 10 || FLAT != 48) begin : g_bad_cfg
        $error("acc_fc: requires 10 neurons, 16 packed 3-channel pixels and RD_LAT >= 1");
    end

    // ----- WGT prefetch: one byte per granted cycle -----
    logic [23:0] weights_q [LANES][2*N_PIX];
    logic pf_active_q, pf_issue;
    logic [8:0] pf_count_q;
    logic [2:0] pf_bank_q;
    logic pf_group_q;
    logic [3:0] pf_pix_q;
    logic [1:0] pf_ch_q;
    typedef struct packed {
        logic valid;
        logic last;
        logic [2:0] bank;
        logic [4:0] word_addr;
        logic [1:0] ch;
    } pf_md_t;
    pf_md_t pf_ret_q;

    assign pf_issue = pf_active_q && prefetch_enable_i &&
                      (pf_count_q < 9'(FC_W_COUNT)) && !prefetch_start_i;
    assign wgt_addr_o = WGT_ADDR_W'(WGT_FC_BASE) + WGT_ADDR_W'(pf_count_q);

    always_ff @(posedge clk_i) begin
        if (rst_ni && !prefetch_start_i && pf_ret_q.valid)
            weights_q[pf_ret_q.bank][pf_ret_q.word_addr][8*pf_ret_q.ch +: 8]
                <= wgt_rdata_i;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            pf_active_q <= 1'b0;
            pf_count_q <= '0;
            pf_bank_q <= '0;
            pf_group_q <= 1'b0;
            pf_pix_q <= '0;
            pf_ch_q <= '0;
            pf_ret_q <= '0;
            weights_ready_o <= 1'b0;
        end else if (prefetch_start_i) begin
            pf_active_q <= 1'b1;
            pf_count_q <= '0;
            pf_bank_q <= '0;
            pf_group_q <= 1'b0;
            pf_pix_q <= '0;
            pf_ch_q <= '0;
            pf_ret_q <= '0;
            weights_ready_o <= 1'b0;
        end else begin
            pf_ret_q.valid <= pf_issue;
            if (pf_issue) begin
                pf_count_q <= pf_count_q + 1'b1;
                pf_ret_q.last <= (pf_count_q == 9'(FC_W_COUNT - 1));
                pf_ret_q.bank <= pf_bank_q;
                pf_ret_q.word_addr <= {pf_group_q, pf_pix_q};
                pf_ret_q.ch <= pf_ch_q;
                if (pf_ch_q == 2'(N_CH - 1)) begin
                    pf_ch_q <= '0;
                    if (pf_pix_q == 4'(N_PIX - 1)) begin
                        pf_pix_q <= '0;
                        if (pf_bank_q == 3'(LANES - 1)) begin
                            pf_bank_q <= '0;
                            pf_group_q <= 1'b1;
                        end else pf_bank_q <= pf_bank_q + 1'b1;
                    end else pf_pix_q <= pf_pix_q + 1'b1;
                end else pf_ch_q <= pf_ch_q + 1'b1;
            end
            // Ready is asserted on the edge that stores the final byte.
            if (pf_ret_q.valid && pf_ret_q.last) begin
                weights_ready_o <= 1'b1;
                pf_active_q <= 1'b0;
            end
        end
    end

    // ----- Issue two groups of 16 packed activation reads -----
    logic issuing, waiting_q, running_q;
    logic group_q;
    logic [3:0] pix_q;
    typedef struct packed {
        logic valid;
        logic first;
        logic last;
        logic group_idx;
    } md_t;
    md_t md_q [RD_LAT];
    md_t ret;
    logic [23:0] rd_weights_q [RD_LAT][LANES];

    assign src_addr_o = ACT_B_WADDR_W'(pix_q);
    assign ret = md_q[RD_LAT-1];

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            issuing <= 1'b0;
            waiting_q <= 1'b0;
            group_q <= 1'b0;
            pix_q <= '0;
        end else if (prefetch_start_i) begin
            issuing <= 1'b0;
            waiting_q <= 1'b0;
            group_q <= 1'b0;
            pix_q <= '0;
        end else if (start_i) begin
            issuing <= weights_ready_o;
            waiting_q <= !weights_ready_o;
            group_q <= 1'b0;
            pix_q <= '0;
        end else if (waiting_q && weights_ready_o) begin
            issuing <= 1'b1;
            waiting_q <= 1'b0;
        end else if (issuing) begin
            if (pix_q == 4'(N_PIX - 1)) begin
                pix_q <= '0;
                group_q <= 1'b1;
                if (group_q) issuing <= 1'b0;
            end else pix_q <= pix_q + 1'b1;
        end
    end

    // Local bank reads are synchronous, aligned to ACT_B's read latency.
    always_ff @(posedge clk_i) begin
        for (int b = 0; b < LANES; b++) begin
            if (issuing) rd_weights_q[0][b] <= weights_q[b][{group_q, pix_q}];
            for (int d = 1; d < RD_LAT; d++)
                rd_weights_q[d][b] <= rd_weights_q[d-1][b];
        end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            for (int d = 0; d < RD_LAT; d++) md_q[d] <= '0;
        end else if (start_i || prefetch_start_i) begin
            for (int d = 0; d < RD_LAT; d++) md_q[d] <= '0;
        end else begin
            md_q[0] <= '{valid: issuing, first: (pix_q == '0),
                         last: (pix_q == 4'(N_PIX - 1)), group_idx: group_q};
            for (int d = 1; d < RD_LAT; d++) md_q[d] <= md_q[d-1];
        end
    end

    // ----- Fifteen registered unsigned-activation x signed-weight products -----
    logic signed [16:0] products_q [LANES][N_CH];
    md_t product_md_q;
    acc_t accum_q [LANES];
    acc_t next_sum [LANES];
    acc_t logits_q [FC_O];
    logic [1:0] groups_done_q;

    always_ff @(posedge clk_i) begin
        if (ret.valid) begin
            for (int b = 0; b < LANES; b++)
                for (int c = 0; c < N_CH; c++)
                    products_q[b][c] <= $signed({1'b0, src_rdata_i[8*c +: 8]}) *
                        $signed(rd_weights_q[RD_LAT-1][b][8*c +: 8]);
        end
    end

    always_comb begin
        for (int b = 0; b < LANES; b++) begin
            next_sum[b] = product_md_q.first
                          ? cfg_bias_i[(product_md_q.group_idx ? LANES : 0) + b]
                          : accum_q[b];
            for (int c = 0; c < N_CH; c++)
                next_sum[b] = next_sum[b] + acc_t'(products_q[b][c]);
        end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            product_md_q <= '0;
            groups_done_q <= '0;
            for (int b = 0; b < LANES; b++) accum_q[b] <= '0;
            for (int o = 0; o < FC_O; o++) logits_q[o] <= '0;
        end else if (start_i || prefetch_start_i) begin
            product_md_q <= '0;
            groups_done_q <= '0;
            for (int b = 0; b < LANES; b++) accum_q[b] <= '0;
        end else begin
            product_md_q <= ret;
            if (product_md_q.valid) begin
                for (int b = 0; b < LANES; b++) begin
                    accum_q[b] <= next_sum[b];
                    if (product_md_q.last)
                        logits_q[(product_md_q.group_idx ? LANES : 0) + b] <= next_sum[b];
                end
                if (product_md_q.last) groups_done_q <= groups_done_q + 1'b1;
            end
        end
    end

    // ----- Serialize completed logits, then publish signed argmax -----
    logic [3:0] wr_idx_q;
    acc_t best_q;
    logic [3:0] best_idx_q;
    assign res_we_o = running_q && !start_i && !prefetch_start_i &&
                     ((wr_idx_q < 4'(LANES) && groups_done_q >= 1) ||
                      (wr_idx_q >= 4'(LANES) && wr_idx_q < 4'(FC_O) && groups_done_q == 2) ||
                      (wr_idx_q == 4'(FC_O) && groups_done_q == 2));
    assign res_addr_o = RES_ADDR_W'(wr_idx_q);
    assign res_wdata_o = (wr_idx_q == 4'(FC_O)) ? 32'(best_idx_q)
                         : logits_q[(wr_idx_q < 4'(FC_O)) ? wr_idx_q : 4'd0];

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            running_q <= 1'b0;
            wr_idx_q <= '0;
            best_q <= '0;
            best_idx_q <= '0;
            done_o <= 1'b0;
        end else if (prefetch_start_i) begin
            running_q <= 1'b0;
            wr_idx_q <= '0;
            best_q <= '0;
            best_idx_q <= '0;
            done_o <= 1'b0;
        end else if (start_i) begin
            running_q <= 1'b1;
            wr_idx_q <= '0;
            best_q <= '0;
            best_idx_q <= '0;
            done_o <= 1'b0;
        end else begin
            done_o <= 1'b0;
            if (res_we_o) begin
                if (wr_idx_q < 4'(FC_O)) begin
                    if (wr_idx_q == '0 || logits_q[wr_idx_q] > best_q) begin
                        best_q <= logits_q[wr_idx_q];
                        best_idx_q <= wr_idx_q;
                    end
                    wr_idx_q <= wr_idx_q + 1'b1;
                end else begin
                    running_q <= 1'b0;
                    done_o <= 1'b1;
                end
            end
        end
    end
endmodule
