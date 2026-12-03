module l2_cache
    import rv32_ooo_pkg::*;
    import mem_pkg::*;
#(
    // Retries after the first writeback attempt. Zero means one attempt.
    parameter int unsigned MAX_WB_RETRIES = 2
) (
    input logic clk_i,
    input logic rst_ni,

    input  logic        l1_req_valid_i,
    output logic        l1_req_ready_o,
    input  l1_l2_req_t  l1_req_i,
    output logic        l1_resp_valid_o,
    input  logic        l1_resp_ready_i,
    output l2_l1_resp_t l1_resp_o,

    data_memory_if.client mem_if,

    output logic mem_error_o,
    output logic mem_fatal_o
);

    typedef enum logic [2:0] {
        S_IDLE, S_LOOKUP, S_REFILL, S_MISS_WB, S_RESP, S_HIT_WB, S_FATAL
    } l2_state_e;

    l2_tag_t              tag_q   [L2_SETS][L2_WAYS];
    logic [L2_WAYS-1:0]   valid_q [L2_SETS];
    logic [L2_WAYS-1:0]   dirty_q [L2_SETS];
    line_data_t           data_q  [L2_SETS][L2_WAYS];
    lru_ranks_t           rank_q  [L2_SETS];
    logic [BIP_CNT_W-1:0] bip_cnt_q;

    l2_state_e   state_q;
    l1_l2_req_t  req_q;
    l2_l1_resp_t resp_q;
    logic        mem_error_q;
    localparam int WB_RETRY_W = MAX_WB_RETRIES == 0 ? 1 : $clog2(64'(MAX_WB_RETRIES) + 64'd1);
    logic [WB_RETRY_W-1:0] wb_retries_q;

    l2_index_t f_set, v_set;
    l2_tag_t   f_tag, v_tag;

    logic f_hit;
    way_t f_way;

    logic       insert_mru;
    way_t       bip_victim;
    way_t       ins_way;
    lru_ranks_t bip_ranks_next;

    logic       xfer_start, xfer_write, xfer_busy, xfer_done, xfer_err;
    line_addr_t xfer_line;
    line_data_t xfer_wdata, xfer_rdata;
    logic       same_set_swap;
    logic       victim_needs_wb;
    logic       promote_hit;
    logic       install_victim;

    assign f_set = l2_index(req_q.fetch_line);
    assign f_tag = l2_tag(req_q.fetch_line);
    assign v_set = l2_index(req_q.victim_line);
    assign v_tag = l2_tag(req_q.victim_line);

    always_comb begin
        f_way = '0;
        f_hit = 1'b0;
        for (int w = 0; w < L2_WAYS; w++) begin
            if (valid_q[f_set][w] && tag_q[f_set][w] == f_tag) begin
                f_way = way_t'(w);
                f_hit = 1'b1;
            end
        end
    end

    // A same-set victim can take the slot vacated by the promoted line.
    assign same_set_swap = f_hit && (f_set == v_set);
    assign ins_way = same_set_swap ? f_way : bip_victim;
    assign insert_mru = (bip_cnt_q == BIP_CNT_W'(BIP_PERIOD - 1));

    l2_bip_lru u_bip (
        .ranks_i      (rank_q[v_set]),
        .valid_i      (valid_q[v_set]),
        .way_i        (ins_way),
        .insert_mru_i (insert_mru),
        .victim_o     (bip_victim),
        .ranks_o      (bip_ranks_next)
    );

    assign victim_needs_wb = req_q.victim_valid && !same_set_swap &&
                             valid_q[v_set][ins_way] && dirty_q[v_set][ins_way];

    // While a writeback runs, the target set is unchanged and ins_way is stable.
    assign xfer_write = (state_q == S_MISS_WB) || (state_q == S_HIT_WB);
    assign xfer_start = !xfer_busy && ((state_q == S_REFILL) || xfer_write);
    assign xfer_line  = xfer_write ? {tag_q[v_set][ins_way], v_set} : req_q.fetch_line;
    assign xfer_wdata = xfer_write ? data_q[v_set][ins_way] : '0;

    line_transfer u_xfer (
        .clk_i   (clk_i),
        .rst_ni  (rst_ni),
        .start_i (xfer_start),
        .write_i (xfer_write),
        .line_i  (xfer_line),
        .wdata_i (xfer_wdata),
        .busy_o  (xfer_busy),
        .done_o  (xfer_done),
        .rdata_o (xfer_rdata),
        .error_o (xfer_err),
        .mem_if  (mem_if)
    );

    assign l1_req_ready_o  = (state_q == S_IDLE);
    assign l1_resp_valid_o = ((state_q == S_LOOKUP) && f_hit) || (state_q == S_RESP);
    assign mem_error_o     = mem_error_q;
    assign mem_fatal_o     = (state_q == S_FATAL);

    always_comb begin
        l1_resp_o = resp_q;
        if (state_q == S_LOOKUP && f_hit) begin
            l1_resp_o.data  = data_q[f_set][f_way];
            l1_resp_o.dirty = dirty_q[f_set][f_way];
            l1_resp_o.error = 1'b0;
        end
    end

    assign promote_hit = (state_q == S_LOOKUP) && f_hit && l1_resp_ready_i;
    assign install_victim = req_q.victim_valid &&
        ((promote_hit && !victim_needs_wb) ||
         (state_q == S_HIT_WB && xfer_done && !xfer_err) ||
         (state_q == S_RESP && l1_resp_ready_i && !resp_q.error));

    always_ff @(posedge clk_i) begin
        if (install_victim) data_q[v_set][ins_way] <= req_q.victim_data;
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            state_q      <= S_IDLE;
            req_q        <= '0;
            resp_q       <= '0;
            bip_cnt_q    <= '0;
            mem_error_q  <= 1'b0;
            wb_retries_q <= '0;
            for (int s = 0; s < L2_SETS; s++) begin
                valid_q[s] <= '0;
                dirty_q[s] <= '0;
                rank_q[s]  <= lru_reset_ranks();
                for (int w = 0; w < L2_WAYS; w++) tag_q[s][w] <= '0;
            end
        end else begin
            if (xfer_done && xfer_err) mem_error_q <= 1'b1;

            if (promote_hit && !(install_victim && same_set_swap)) begin
                valid_q[f_set][f_way] <= 1'b0;
                dirty_q[f_set][f_way] <= 1'b0;
            end
            if (install_victim) begin
                tag_q[v_set][ins_way]   <= v_tag;
                valid_q[v_set][ins_way] <= 1'b1;
                dirty_q[v_set][ins_way] <= req_q.victim_dirty;
                rank_q[v_set]          <= bip_ranks_next;
                bip_cnt_q              <= insert_mru ? '0 : bip_cnt_q + 1'b1;
            end

            case (state_q)
                S_IDLE: begin
                    if (l1_req_valid_i) begin
                        req_q        <= l1_req_i;
                        wb_retries_q <= '0;
                        state_q      <= S_LOOKUP;
                    end
                end
                S_LOOKUP: begin
                    if (!f_hit) begin
                        state_q <= S_REFILL;
                    end else if (promote_hit) begin
                        state_q <= victim_needs_wb ? S_HIT_WB : S_IDLE;
                    end
                end
                S_REFILL: begin
                    if (xfer_done) begin
                        // A memory fill goes straight into L1 in the exclusive hierarchy.
                        resp_q.data  <= xfer_rdata;
                        resp_q.dirty <= 1'b0;
                        resp_q.error <= xfer_err;
                        state_q <= !xfer_err && victim_needs_wb ? S_MISS_WB : S_RESP;
                    end
                end
                S_MISS_WB, S_HIT_WB: begin
                    if (xfer_done) begin
                        if (!xfer_err) begin
                            state_q <= state_q == S_HIT_WB ? S_IDLE : S_RESP;
                        end else if (wb_retries_q == WB_RETRY_W'(MAX_WB_RETRIES)) begin
                            // Keep the dirty resident and the captured L1 victim
                            // intact until the system handles the fatal fault.
                            state_q <= S_FATAL;
                        end else begin
                            // The transfer engine restarts at word zero.
                            wb_retries_q <= wb_retries_q + 1'b1;
                        end
                    end
                end
                S_RESP: begin
                    if (l1_resp_ready_i) state_q <= S_IDLE;
                end
                S_FATAL: state_q <= S_FATAL;
                default: state_q <= S_IDLE;
            endcase
        end
    end

endmodule
