module l1_tree_plru (
    input  logic [2:0] plru_bits,
    input  logic [1:0] accessed_way,
    output logic [2:0] updated_bits,
    output logic [1:0] victim_way
);

    // Bit 2 selects the pair (0 = ways 0/1, 1 = ways 2/3); bits 1 and 0 pick the way within it (0 = lower way).
    always_comb begin
        updated_bits = plru_bits; // Update the tree after accessing a way.
        case (accessed_way)
            2'd0: begin updated_bits[2] = 1'b1; updated_bits[1] = 1'b1; end
            2'd1: begin updated_bits[2] = 1'b1; updated_bits[1] = 1'b0; end
            2'd2: begin updated_bits[2] = 1'b0; updated_bits[0] = 1'b1; end
            2'd3: begin updated_bits[2] = 1'b0; updated_bits[0] = 1'b0; end
            default: updated_bits = plru_bits;
        endcase

        // Follow the tree bits to choose a victim.
        if (plru_bits[2] == 1'b0)
            victim_way = plru_bits[1] ? 2'd1 : 2'd0;
        else
            victim_way = plru_bits[0] ? 2'd3 : 2'd2;
    end

endmodule
