
module l1_cache
    import rv32_ooo_pkg::*;
    import mem_pkg::*;
(
    input logic clk_i,
    input logic rst_ni,

    data_memory_if.server lsu_if,

    output logic        l2_req_valid_o,
    input  logic        l2_req_ready_i,
    output l1_l2_req_t  l2_req_o,
    input  logic        l2_resp_valid_i,
    output logic        l2_resp_ready_o,
    input  l2_l1_resp_t l2_resp_i
);

    typedef enum logic [2:0] {
        S_IDLE, S_LOOKUP, S_MISS_REQ, S_MISS_WAIT, S_RESP
    } l1_state_e;

    l1_tag_t            tag_q   [L1_SETS][L1_WAYS];
    logic [L1_WAYS-1:0] valid_q [L1_SETS];
    logic [L1_WAYS-1:0] dirty_q [L1_SETS];
    line_data_t         data_q  [L1_SETS][L1_WAYS];
    logic [2:0]         plru_q  [L1_SETS];

    l1_state_e state_q;
    word_t     req_addr_q;
    logic      req_write_q;
    word_t     req_wdata_q;
    byte_en_t  req_be_q;

    word_t      resp_data_q;
    logic       resp_err_q;
    way_t       victim_way_q;
    l1_l2_req_t l2_req_q;

    line_addr_t req_line;
    l1_index_t  set;
    l1_tag_t    tag;
    word_off_t  woff;

    logic cache_hit;
    way_t hit_way;

    way_t       plru_access_way;
    logic [2:0] plru_next;
    way_t       plru_victim;
    way_t       victim_way;

    logic       data_we;
    way_t       data_wway;
    line_data_t data_wline;
    logic       refill_valid;
    word_t      refill_word;

    assign req_line = line_of(req_addr_q);
    assign set      = l1_index(req_line);
    assign tag      = l1_tag(req_line);
    assign woff     = word_of(req_addr_q);

    always_comb begin
        hit_way   = '0;
        cache_hit = 1'b0;
        for (int w = 0; w < L1_WAYS; w++) begin
            if (valid_q[set][w] && tag_q[set][w] == tag) begin
                hit_way = way_t'(w);
                cache_hit = 1'b1;
            end
        end
    end

    assign plru_access_way = (state_q == S_MISS_WAIT) ? victim_way_q : hit_way;

    l1_tree_plru u_plru (
        .plru_bits    (plru_q[set]),
        .accessed_way (plru_access_way),
        .updated_bits (plru_next),
        .victim_way   (plru_victim)
    );

    always_comb begin
        victim_way = plru_victim;
        for (int w = L1_WAYS - 1; w >= 0; w--) begin
            if (!valid_q[set][w]) victim_way = way_t'(w);
        end
    end

    line_data_t hit_line, fill_line;
    always_comb begin
        hit_line  = data_q[set][hit_way];
        fill_line = l2_resp_i.data;
        if (req_write_q) begin
            hit_line[woff]  = merge_bytes(hit_line[woff], req_wdata_q, req_be_q);
            fill_line[woff] = merge_bytes(fill_line[woff], req_wdata_q, req_be_q);
        end
    end

    always_comb begin
        data_we    = 1'b0;
        data_wway  = '0;
        data_wline = '0;
        if (state_q == S_LOOKUP && cache_hit && req_write_q) begin
            data_we    = 1'b1;
            data_wway  = hit_way;
            data_wline = hit_line;
        end else if (refill_valid && !l2_resp_i.error) begin
            data_we    = 1'b1;
            data_wway  = victim_way_q;
            data_wline = fill_line;
        end
    end

    always_ff @(posedge clk_i) begin
        if (data_we) data_q[set][data_wway] <= data_wline;
    end

    // Forward the incoming word while filling L1. S_RESP holds it if the LSU stalls.
    assign refill_valid = l2_resp_ready_o && l2_resp_valid_i;
    assign refill_word  = (req_write_q || l2_resp_i.error) ? '0 : l2_resp_i.data[woff];
    assign lsu_if.request_ready  = (state_q == S_IDLE);
    assign lsu_if.response_valid = (state_q == S_RESP) || refill_valid;
    assign lsu_if.read_data      = refill_valid ? refill_word : resp_data_q;
    assign lsu_if.error          = refill_valid ? l2_resp_i.error : resp_err_q;

    assign l2_req_valid_o  = (state_q == S_MISS_REQ);
    assign l2_req_o        = l2_req_q;
    assign l2_resp_ready_o = (state_q == S_MISS_WAIT);

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            state_q      <= S_IDLE;
            req_addr_q   <= '0;
            req_write_q  <= 1'b0;
            req_wdata_q  <= '0;
            req_be_q     <= '0;
            resp_data_q  <= '0;
            resp_err_q   <= 1'b0;
            victim_way_q <= '0;
            l2_req_q     <= '0;
            for (int s = 0; s < L1_SETS; s++) begin
                valid_q[s] <= '0;
                dirty_q[s] <= '0;
                plru_q[s]  <= '0;
                for (int w = 0; w < L1_WAYS; w++) tag_q[s][w] <= '0;
            end
        end else begin
            case (state_q)
                S_IDLE: begin
                    if (lsu_if.request_valid) begin
                        state_q     <= S_LOOKUP;
                        req_addr_q  <= lsu_if.address;
                        req_write_q <= lsu_if.write;
                        req_wdata_q <= lsu_if.write_data;
                        req_be_q    <= lsu_if.byte_enable;
                    end
                end
                // Check tags combinationally on req_addr_q
                S_LOOKUP: begin
                    if (cache_hit) begin
                        resp_data_q <= req_write_q ? '0 : data_q[set][hit_way][woff];
                        if (req_write_q) dirty_q[set][hit_way] <= 1'b1;
                        resp_err_q  <= 1'b0;
                        plru_q[set] <= plru_next;
                        state_q    <= S_RESP;
                    end else begin
                        victim_way_q          <= victim_way;
                        l2_req_q.fetch_line   <= req_line;
                        l2_req_q.victim_valid <= valid_q[set][victim_way];
                        l2_req_q.victim_dirty <= dirty_q[set][victim_way];
                        l2_req_q.victim_line  <= {tag_q[set][victim_way], set};
                        l2_req_q.victim_data  <= data_q[set][victim_way];
                        state_q               <= S_MISS_REQ;
                    end
                end
                S_MISS_REQ: begin
                    if (l2_req_ready_i) state_q <= S_MISS_WAIT;
                end
                S_MISS_WAIT: begin
                    if (refill_valid) begin
                        // Keep the old victim resident until the exchange succeeds.
                        if (!l2_resp_i.error) begin
                            tag_q[set][victim_way_q]   <= tag;
                            valid_q[set][victim_way_q] <= 1'b1;
                            dirty_q[set][victim_way_q] <= l2_resp_i.dirty || req_write_q;
                            plru_q[set]               <= plru_next;
                        end
                        if (lsu_if.response_ready) begin
                            state_q <= S_IDLE;
                        end else begin
                            resp_data_q <= refill_word;
                            resp_err_q  <= l2_resp_i.error;
                            state_q     <= S_RESP;
                        end
                    end
                end
                S_RESP: begin
                    if (lsu_if.response_ready) state_q <= S_IDLE;
                end
                default: state_q <= S_IDLE;
            endcase
        end
    end

endmodule
