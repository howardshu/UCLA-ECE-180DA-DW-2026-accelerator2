// register ready table
// 64 registers, 4 combinational reads, 2 sequential writes
// we read on dispatch and write on writeback, dispatch has priority over writeback
// combinational bypass + branch recovery implemented

module ready_table
    import rv32_ooo_pkg::*;
(
    input  logic clk_i,
    input  logic rst_ni,

    // dispatch: clear ready bit to 0
    // Lane 0
    input  logic      dispatch_valid_0_i,
    input  logic      has_dest_0_i,
    input  phys_reg_t pdst_0_i,

    // Lane 1
    input  logic      dispatch_valid_1_i,
    input  logic      has_dest_1_i,
    input  phys_reg_t pdst_1_i,

    // writeback: set ready bit to 1
    // channel 0
    input  logic      wb_valid_0_i,
    input  phys_reg_t wb_pdst_0_i,
    input  logic      wb_under_branch_0_i,

    // channel 1
    input  logic      wb_valid_1_i,
    input  phys_reg_t wb_pdst_1_i,
    input  logic      wb_under_branch_1_i,

    input  logic      branch_mispredict_i,

    // 4 query ports for issue queue
    input  phys_reg_t raddr_0_i,
    output logic      rready_0_o,

    input  phys_reg_t raddr_1_i,
    output logic      rready_1_o,

    input  phys_reg_t raddr_2_i,
    output logic      rready_2_o,

    input  phys_reg_t raddr_3_i,
    output logic      rready_3_o,

    // Full 64-bit ready vector (includes this-cycle writeback)
    output logic [PHYS_REG_COUNT-1:0] ready_table_comb_o
);

    // 64-bit ready register
    logic [PHYS_REG_COUNT-1:0] ready_q;

    // check if we are actually writing a register
    logic wb0_effective, wb1_effective;
    assign wb0_effective = wb_valid_0_i && !(branch_mispredict_i && wb_under_branch_0_i) && (wb_pdst_0_i != '0);
    assign wb1_effective = wb_valid_1_i && !(branch_mispredict_i && wb_under_branch_1_i) && (wb_pdst_1_i != '0);

    // check if we are dispatching a register
    logic disp0_effective, disp1_effective;
    assign disp0_effective = dispatch_valid_0_i && has_dest_0_i && (pdst_0_i != '0);
    assign disp1_effective = dispatch_valid_1_i && has_dest_1_i && (pdst_1_i != '0);

    // update ready bits on sequential writes/dispatches
    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            ready_q    <= '1;
            ready_q[0] <= 1'b1;
        end else begin
            if (wb0_effective) begin
                ready_q[wb_pdst_0_i] <= 1'b1;
            end
            if (wb1_effective) begin
                ready_q[wb_pdst_1_i] <= 1'b1;
            end
            // dispatches override writebacks
            if (disp0_effective) begin
                ready_q[pdst_0_i] <= 1'b0;
            end
            if (disp1_effective) begin
                ready_q[pdst_1_i] <= 1'b0;
            end

            ready_q[0] <= 1'b1;
        end
    end

    // combinational bypass
    function automatic logic is_ready(input phys_reg_t raddr);
        if (raddr == '0) begin
            is_ready = 1'b1; // p0 is always ready
        end else if (disp1_effective && (pdst_1_i == raddr)) begin
            is_ready = 1'b0; // Dispatched this cycle
        end else if (disp0_effective && (pdst_0_i == raddr)) begin
            is_ready = 1'b0; // Dispatched this cycle
        end else if (wb1_effective && (wb_pdst_1_i == raddr)) begin
            is_ready = 1'b1; // Completed this cycle
        end else if (wb0_effective && (wb_pdst_0_i == raddr)) begin
            is_ready = 1'b1; // Completed this cycle
        end else begin
            is_ready = ready_q[raddr];
        end
    endfunction

    // 4 query ports
    assign rready_0_o = is_ready(raddr_0_i);
    assign rready_1_o = is_ready(raddr_1_i);
    assign rready_2_o = is_ready(raddr_2_i);
    assign rready_3_o = is_ready(raddr_3_i);

    always_comb begin
        ready_table_comb_o = ready_q;
        if (wb0_effective)   ready_table_comb_o[wb_pdst_0_i] = 1'b1;
        if (wb1_effective)   ready_table_comb_o[wb_pdst_1_i] = 1'b1;
        if (disp0_effective) ready_table_comb_o[pdst_0_i]    = 1'b0;
        if (disp1_effective) ready_table_comb_o[pdst_1_i]    = 1'b0;
        ready_table_comb_o[0] = 1'b1;
    end

endmodule
