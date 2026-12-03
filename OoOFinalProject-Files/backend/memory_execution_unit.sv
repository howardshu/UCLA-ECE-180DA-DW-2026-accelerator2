// Memory Execution Unit
// 1-entry holding register bridging UIQ and backend_memory_if (LSU).
// Handles LSU backpressure, enforces 1-entry staging, and squashes
// speculative uops on branch mispredict.

module memory_execution_unit
    import rv32_ooo_pkg::*;
(
    // System Clock and Synchronous Active-Low Reset
    input  logic              clk_i,
    input  logic              rst_ni,

    // Issue Queue Handshake (Producer Side)
    input  logic              issue_valid_i,
    output logic              issue_ready_o,
    input  renamed_uop_t      issue_uop_i,
    input  logic [XLEN-1:0]   src1_value_i,
    input  logic [XLEN-1:0]   src2_value_i,

    // ROB Head Tracking & Branch Recovery
    input  rob_tag_t          rob_head_tag_i,
    input  logic              branch_mispredict_i,

    // LSU Interface (backend_memory_if) (Consumer Side)
    output logic              lsu_issue_valid_o,
    input  logic              lsu_issue_ready_i,
    output renamed_uop_t      lsu_issue_uop_o,
    output logic [XLEN-1:0]   lsu_source_1_o,
    output logic [XLEN-1:0]   lsu_source_2_o,
    output rob_tag_t          lsu_rob_head_tag_o
);

    // =========================================================================
    // Internal Holding Register
    // =========================================================================
    logic                  valid_q;
    renamed_uop_t          uop_q;
    logic [XLEN-1:0]       src1_q;
    logic [XLEN-1:0]       src2_q;

    // =========================================================================
    // Flow Control & Handshake Logic
    // =========================================================================

    // Ready for a new uop when empty or when draining the current uop to LSU this cycle.
    assign issue_ready_o = !valid_q || lsu_issue_ready_i;

    // Output to LSU:
    // Assert issue_valid_o when buffer is valid and not squashed by an active branch mispredict.
    assign lsu_issue_valid_o   = valid_q && !(branch_mispredict_i && uop_q.under_unresolved_branch);
    assign lsu_issue_uop_o     = uop_q;
    assign lsu_source_1_o      = src1_q;
    assign lsu_source_2_o      = src2_q;
    assign lsu_rob_head_tag_o  = rob_head_tag_i;

    // =========================================================================
    // Sequential State Update (Synchronous Active-Low Reset)
    // =========================================================================
    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            valid_q <= 1'b0;
            uop_q   <= '0;
            src1_q  <= '0;
            src2_q  <= '0;
        end else begin
            logic flush_existing;
            logic drain_existing;

            flush_existing = valid_q && branch_mispredict_i && uop_q.under_unresolved_branch;
            drain_existing = valid_q && lsu_issue_ready_i;

            if (issue_valid_i && issue_ready_o) begin
                // Accept new uop from UIQ
                if (branch_mispredict_i && issue_uop_i.under_unresolved_branch) begin
                    // Incoming uop is squashed by branch mispredict
                    valid_q <= 1'b0;
                    uop_q   <= '0;
                    src1_q  <= '0;
                    src2_q  <= '0;
                end else begin
                    valid_q <= 1'b1;
                    uop_q   <= issue_uop_i;
                    src1_q  <= src1_value_i;
                    src2_q  <= src2_value_i;
                end
            end else if (flush_existing || drain_existing) begin
                // Held uop is drained to LSU or squashed, and no new uop is accepted
                valid_q <= 1'b0;
                uop_q   <= '0;
                src1_q  <= '0;
                src2_q  <= '0;
            end
        end
    end

endmodule
