//LRU victim selection and MRU/LRU rank-update logic for the BIP replacement policy. 
//The L2 cache controller handles the 1-in-32 insertion decision.

module l2_bip_lru
    import mem_pkg::*;
(
    input  lru_ranks_t         ranks_i,
    input  logic [L2_WAYS-1:0] valid_i,
    input  way_t               way_i,
    input  logic               insert_mru_i,
    output way_t               victim_o,
    output lru_ranks_t         ranks_o
);

    // Rank 0 is MRU, rank 3 is LRU

    // Choose an invalid way first, otherwise replace the LRU way.
    always_comb begin
        logic found;
        victim_o = '0;
        found    = 1'b0;
        for (int i = 0; i < L2_WAYS; i++) begin
            if (!valid_i[i] && !found) begin
                victim_o = way_t'(i);
                found    = 1'b1;
            end
        end
        if (!found) begin
            for (int i = 0; i < L2_WAYS; i++)
                if (ranks_i[i] == 2'd3) victim_o = way_t'(i);
        end
    end

    // Move the selected way to MRU or LRU.
    // The BIP counter in l2_cache controls insert_mru_i.
    always_comb begin
        lru_rank_t old_rank;
        old_rank = ranks_i[way_i];
        for (int i = 0; i < L2_WAYS; i++) begin
            if (way_t'(i) == way_i)
                ranks_o[i] = insert_mru_i ? 2'd0 : 2'd3;
            else if (insert_mru_i && ranks_i[i] < old_rank)
                ranks_o[i] = ranks_i[i] + 2'd1;
            else if (!insert_mru_i && ranks_i[i] > old_rank)
                ranks_o[i] = ranks_i[i] - 2'd1;
            else
                ranks_o[i] = ranks_i[i];
        end
    end

endmodule

