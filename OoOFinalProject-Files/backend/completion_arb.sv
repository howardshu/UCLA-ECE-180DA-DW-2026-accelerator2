// Dynamic Completion Arbiter
//
// Pure combinational priority arbiter. Accepts results from up to six
// functional units and routes them to the two completion channels consumed
// by the Frontend ROB, the Physical Register File, and the Ready Table.
//
// Priority (highest → lowest): LSU > CSR > Branch > ALU 0 > ALU 1 > ALU 2
//
// Mispredict gating
// -----------------
// When branch_mispredict_i is asserted, any result whose
// under_unresolved_branch flag is set is treated as non-effective and is
// suppressed before reaching any output. Sources that are cleared (ready)
// on the same cycle as a mispredict still commit normally.
//
// CDB broadcast
// -------------
// The two completion output channels (completion_valid_0_o / completion_0_o
// and completion_valid_1_o / completion_1_o) ARE the Common Data Bus.
// backend_top should fan these wires to both the Frontend interface AND to
// the Issue Queue so that waiting IQ entries can capture forwarded operand
// values in the same cycle they are written. No separate bus is needed.

module completion_arb
    import rv32_ooo_pkg::*;
(
    // ── Mispredict kill ──────────────────────────────────────────────────────
    input  logic              branch_mispredict_i,

    // ── Producer: ALU 0 ──────────────────────────────────────────────────────
    input  logic              alu0_valid_i,
    output logic              alu0_ready_o,
    input  execution_result_t alu0_result_i,

    // ── Producer: ALU 1 ──────────────────────────────────────────────────────
    input  logic              alu1_valid_i,
    output logic              alu1_ready_o,
    input  execution_result_t alu1_result_i,

    // ── Producer: ALU 2 ──────────────────────────────────────────────────────
    input  logic              alu2_valid_i,
    output logic              alu2_ready_o,
    input  execution_result_t alu2_result_i,

    // ── Producer: Branch / Jump ──────────────────────────────────────────────
    input  logic              br_valid_i,
    output logic              br_ready_o,
    input  execution_result_t br_result_i,

    // ── Producer: CSR ────────────────────────────────────────────────────────
    input  logic              csr_valid_i,
    output logic              csr_ready_o,
    input  execution_result_t csr_result_i,

    // ── Producer: LSU (load/store result from memory team) ───────────────────
    input  logic              lsu_valid_i,
    output logic              lsu_ready_o,
    input  execution_result_t lsu_result_i,

    // ── Completion channel 0 (highest priority result) ───────────────────────
    // These signals double as CDB channel 0: fan to frontend AND issue queue.
    output logic              completion_valid_0_o,
    output execution_result_t completion_0_o,

    // ── Completion channel 1 (second result, when two are available) ─────────
    // These signals double as CDB channel 1: fan to frontend AND issue queue.
    output logic              completion_valid_1_o,
    output execution_result_t completion_1_o,

    // ── PRF write port 0 ─────────────────────────────────────────────────────
    output logic              prf_we_0_o,
    output phys_reg_t         prf_waddr_0_o,
    output logic [XLEN-1:0]   prf_wdata_0_o,

    // ── PRF write port 1 ─────────────────────────────────────────────────────
    output logic              prf_we_1_o,
    output phys_reg_t         prf_waddr_1_o,
    output logic [XLEN-1:0]   prf_wdata_1_o,

    // ── Ready Table writeback port 0 ─────────────────────────────────────────
    output logic              rt_wb_valid_0_o,
    output phys_reg_t         rt_wb_pdst_0_o,
    output logic              rt_wb_under_branch_0_o,

    // ── Ready Table writeback port 1 ─────────────────────────────────────────
    output logic              rt_wb_valid_1_o,
    output phys_reg_t         rt_wb_pdst_1_o,
    output logic              rt_wb_under_branch_1_o
);

    // =========================================================================
    // Step 1 — Effective (mispredict-gated) valid signal per source
    //
    // A result is effective if it is valid AND it has not been squashed by an
    // in-progress branch mispredict. Non-speculative results (under_unresolved
    // _branch == 0) are never squashed and always pass through.
    // =========================================================================

    logic eff_lsu, eff_csr, eff_br, eff_alu0, eff_alu1, eff_alu2;

    assign eff_lsu  = lsu_valid_i  && !(branch_mispredict_i && lsu_result_i.under_unresolved_branch);
    assign eff_csr  = csr_valid_i  && !(branch_mispredict_i && csr_result_i.under_unresolved_branch);
    assign eff_br   = br_valid_i   && !(branch_mispredict_i && br_result_i.under_unresolved_branch);
    assign eff_alu0 = alu0_valid_i && !(branch_mispredict_i && alu0_result_i.under_unresolved_branch);
    assign eff_alu1 = alu1_valid_i && !(branch_mispredict_i && alu1_result_i.under_unresolved_branch);
    assign eff_alu2 = alu2_valid_i && !(branch_mispredict_i && alu2_result_i.under_unresolved_branch);

    // =========================================================================
    // Step 2 — Two-pass priority encoder
    //
    // Priority: LSU (0) > CSR (1) > Branch (2) > ALU 0 (3) > ALU 1 (4) > ALU 2 (5)
    //
    // chan0_X: source X wins channel 0
    // chan1_X: source X wins channel 1
    //
    // A source wins channel 0 iff it is effective and all higher-priority
    // sources are not effective. A source wins channel 1 iff it is effective
    // and exactly one higher-priority source already claimed channel 0.
    // =========================================================================

    // Channel 0 selects (mutually exclusive, one-hot or all-zero)
    logic chan0_lsu, chan0_csr, chan0_br, chan0_alu0, chan0_alu1, chan0_alu2;

    assign chan0_lsu  = eff_lsu;
    assign chan0_csr  = eff_csr  && !eff_lsu;
    assign chan0_br   = eff_br   && !eff_lsu && !eff_csr;
    assign chan0_alu0 = eff_alu0 && !eff_lsu && !eff_csr && !eff_br;
    assign chan0_alu1 = eff_alu1 && !eff_lsu && !eff_csr && !eff_br && !eff_alu0;
    assign chan0_alu2 = eff_alu2 && !eff_lsu && !eff_csr && !eff_br && !eff_alu0 && !eff_alu1;

    // Channel 1 selects (mutually exclusive, one-hot or all-zero)
    // LSU is highest priority and can never be the second result.
    logic chan1_csr, chan1_br, chan1_alu0, chan1_alu1, chan1_alu2;

    assign chan1_csr  = eff_csr  && chan0_lsu;
    assign chan1_br   = eff_br   && (chan0_lsu || chan0_csr) && !chan1_csr;
    assign chan1_alu0 = eff_alu0 && (chan0_lsu || chan0_csr || chan0_br) && !(chan1_csr || chan1_br);
    assign chan1_alu1 = eff_alu1 && (chan0_lsu || chan0_csr || chan0_br || chan0_alu0) && !(chan1_csr || chan1_br || chan1_alu0);
    assign chan1_alu2 = eff_alu2 && (chan0_lsu || chan0_csr || chan0_br || chan0_alu0 || chan0_alu1) && !(chan1_csr || chan1_br || chan1_alu0 || chan1_alu1);

    // =========================================================================
    // Step 3 — Ready (backpressure) signals
    //
    // A source is accepted (ready = 1) exactly when it has been selected for
    // one of the two channels. Sources that are valid but not selected must
    // hold their result and retry next cycle.
    //
    // Note: a source that is valid but gated by mispredict gets ready = 0.
    // The FU discards its result register on the same cycle via the global
    // flush/mispredict signal; the backpressure from ready = 0 is harmless.
    // =========================================================================

    assign lsu_ready_o  = chan0_lsu;                   // LSU can only win channel 0
    assign csr_ready_o  = chan0_csr  || chan1_csr;
    assign br_ready_o   = chan0_br   || chan1_br;
    assign alu0_ready_o = chan0_alu0 || chan1_alu0;
    assign alu1_ready_o = chan0_alu1 || chan1_alu1;
    assign alu2_ready_o = chan0_alu2 || chan1_alu2;

    // =========================================================================
    // Step 4 — Channel 0 output mux
    // =========================================================================

    assign completion_valid_0_o = chan0_lsu || chan0_csr || chan0_br || chan0_alu0 || chan0_alu1 || chan0_alu2;

    always_comb begin
        if      (chan0_lsu)  completion_0_o = lsu_result_i;
        else if (chan0_csr)  completion_0_o = csr_result_i;
        else if (chan0_br)   completion_0_o = br_result_i;
        else if (chan0_alu0) completion_0_o = alu0_result_i;
        else if (chan0_alu1) completion_0_o = alu1_result_i;
        else if (chan0_alu2) completion_0_o = alu2_result_i;
        else                 completion_0_o = '0;
    end

    // =========================================================================
    // Step 5 — Channel 1 output mux
    // =========================================================================

    assign completion_valid_1_o = chan1_csr || chan1_br || chan1_alu0 || chan1_alu1 || chan1_alu2;

    always_comb begin
        if      (chan1_csr)  completion_1_o = csr_result_i;
        else if (chan1_br)   completion_1_o = br_result_i;
        else if (chan1_alu0) completion_1_o = alu0_result_i;
        else if (chan1_alu1) completion_1_o = alu1_result_i;
        else if (chan1_alu2) completion_1_o = alu2_result_i;
        else                 completion_1_o = '0;
    end

    // =========================================================================
    // Step 6 — Fan-out to PRF write ports
    //
    // Only fire when writeback_valid = 1. Stores complete their ROB entry but
    // set writeback_valid = 0 so no register is overwritten.
    // =========================================================================

    assign prf_we_0_o    = completion_valid_0_o && completion_0_o.writeback_valid;
    assign prf_waddr_0_o = completion_0_o.writeback_pdst;
    assign prf_wdata_0_o = completion_0_o.value;

    assign prf_we_1_o    = completion_valid_1_o && completion_1_o.writeback_valid;
    assign prf_waddr_1_o = completion_1_o.writeback_pdst;
    assign prf_wdata_1_o = completion_1_o.value;

    // =========================================================================
    // Step 7 — Fan-out to Ready Table writeback ports
    //
    // rt_wb_valid marks the destination register as ready. Under-branch flag
    // is passed through; the ready table independently gates it on mispredict,
    // providing belt-and-suspenders safety on top of the eff_X gating above.
    // =========================================================================

    assign rt_wb_valid_0_o        = completion_valid_0_o && completion_0_o.writeback_valid;
    assign rt_wb_pdst_0_o         = completion_0_o.writeback_pdst;
    assign rt_wb_under_branch_0_o = completion_0_o.under_unresolved_branch;

    assign rt_wb_valid_1_o        = completion_valid_1_o && completion_1_o.writeback_valid;
    assign rt_wb_pdst_1_o         = completion_1_o.writeback_pdst;
    assign rt_wb_under_branch_1_o = completion_1_o.under_unresolved_branch;

endmodule

