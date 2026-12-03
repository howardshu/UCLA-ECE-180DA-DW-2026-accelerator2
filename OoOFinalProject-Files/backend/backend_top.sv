// this file defines the backend-frontend interface
// it owns all the internal backend interfaces and signals
// it instantiates the backend submodules and connects them together


// this entire thing is purely combinational - it's wiring
module backend_top
    import rv32_ooo_pkg::*;
    import uiq_pkg::*;
(
    frontend_backend_if.backend  fb_if,
    backend_memory_if.backend    mem_if,
    csr_accelerator_if.csr acc_if
);

    // ALU issue queue connections
    logic alu0_issue_valid, alu0_issue_ready;
    logic alu1_issue_valid, alu1_issue_ready;
    logic alu2_issue_valid, alu2_issue_ready;

    uiq_pkg::uiq_issue_t alu0_issue;
    uiq_pkg::uiq_issue_t alu1_issue;
    uiq_pkg::uiq_issue_t alu2_issue;

    logic csr_issue_valid, csr_issue_ready;
    uiq_pkg::uiq_issue_t csr_issue;

    logic csr_completion_valid, csr_completion_ready;
    execution_result_t csr_completion_result;

    // =========================================================================
    // Issue Queue
    // =========================================================================

    // CDB wires — declared here so the IQ instantiation below can reference them;
    // driven by completion_arb further down.
    logic              cdb_valid_0;
    execution_result_t cdb_result_0;
    logic              cdb_valid_1;
    execution_result_t cdb_result_1;

    // Ready-table dispatch write ports — driven by the IQ (accepted lanes only)
    logic     iq_rt_we_0,       iq_rt_we_1;
    logic     iq_rt_has_dest_0, iq_rt_has_dest_1;
    phys_reg_t iq_rt_pdst_0,    iq_rt_pdst_1;

    // LSU / Memory execution unit handshake
    logic lsu_issue_valid;
    logic mem_issue_ready;
    uiq_issue_t lsu_data_i;

    // Branch issue-queue output
    logic br_issue_valid;
    logic br_issue_ready;
    uiq_issue_t branch_unit_data_i;

    uiq u_uiq (
        //INPUTS
            .clk_i                     (fb_if.clk_i),
            .rst_ni                    (fb_if.rst_ni),

            // Frontend dispatch
            .dispatch_count_i         (fb_if.dispatch_count),
            .dispatch_bundle_i        (fb_if.dispatch_bundle),
            .dispatch_accept_count_o  (fb_if.dispatch_accept_count),

            // Physical register file values and ready bits
            .prf_src1_val_0_i         (prf_rdata_0),
            .prf_src1_rdy_0_i         (rt_rready_0),
            .prf_src2_val_0_i         (prf_rdata_1),
            .prf_src2_rdy_0_i         (rt_rready_1),
            .prf_src1_val_1_i         (prf_rdata_2),
            .prf_src1_rdy_1_i         (rt_rready_2),
            .prf_src2_val_1_i         (prf_rdata_3),
            .prf_src2_rdy_1_i         (rt_rready_3),

            // Completion bus / wakeup
            .completion_valid_0_i     (cdb_valid_0),
            .completion_0_i           (cdb_result_0),
            .completion_valid_1_i     (cdb_valid_1),
            .completion_1_i           (cdb_result_1),

            // Branch resolution and ROB head
            .branch_resolve_valid_i   (br_resolve_valid),
            .branch_mispredict_i      (br_mispredict),
            .branch_result_tag_i      (br_result_tag),
            .rob_head_tag_i           (fb_if.rob_head_tag),

            // ALU ready handshakes
            .issue_alu0_ready_i       (alu0_issue_ready),
            .issue_alu1_ready_i       (alu1_issue_ready),
            .issue_alu2_ready_i       (alu2_issue_ready),

            // LSU ready handshakes
            .issue_mem_ready_i        (mem_issue_ready),
            .issue_branch_ready_i     (br_issue_ready),
            .issue_csr_ready_i        (csr_issue_ready),
        //OUTPUTS
            // ALU issue outputs
            .issue_alu0_valid_o       (alu0_issue_valid),
            .issue_alu0_o             (alu0_issue),
            .issue_alu1_valid_o       (alu1_issue_valid),
            .issue_alu1_o             (alu1_issue),
            .issue_alu2_valid_o       (alu2_issue_valid),
            .issue_alu2_o             (alu2_issue),

            // Other execution-unit issue outputs
            .issue_mem_valid_o        (lsu_issue_valid),
            .issue_mem_o              (lsu_data_i),
            .issue_branch_valid_o     (br_issue_valid),
            .issue_branch_o           (branch_unit_data_i),
            .issue_csr_valid_o        (csr_issue_valid),
            .issue_csr_o              (csr_issue),

            // Ready-table dispatch writes (accepted lanes only)
            .rt_dispatch_we_0_o       (iq_rt_we_0),
            .rt_dispatch_has_dest_0_o (iq_rt_has_dest_0),
            .rt_dispatch_pdst_0_o     (iq_rt_pdst_0),
            .rt_dispatch_we_1_o       (iq_rt_we_1),
            .rt_dispatch_has_dest_1_o (iq_rt_has_dest_1),
            .rt_dispatch_pdst_1_o     (iq_rt_pdst_1)
    );


    // =========================================================================
    // Mispredict flush — shared signal for completion_arb and IQ flush
    // =========================================================================
    logic flush_valid;
    rob_tag_t flush_tag;


    // =========================================================================
    // Branch Resolution
    // =========================================================================

    // Wires from branch_resolution to fb_if — driven here, not in the sub-module.
    logic            br_resolve_valid;
    logic            br_mispredict;
    rob_tag_t        br_result_tag;
    logic [XLEN-1:0] br_result_pc;

    // completion_arb -> branch_resolution back-pressure
    logic br_completion_ready;

    // branch_resolution output completion beat
    logic            br_completion_valid;
    execution_result_t br_completion_result;

    // IQ -> branch unit handshake is declared above, beside the UIQ.

    branch_resolution u_branch_resolution (
        .clk_i                    (fb_if.clk_i),
        .rst_ni                   (fb_if.rst_ni),

        // Issue queue -> branch unit
        .issue_valid_i            (br_issue_valid),
        .issue_ready_o            (br_issue_ready),

        .rs1_data_i               (branch_unit_data_i.src1_value),
        .rs2_data_i               (branch_unit_data_i.src2_value),
        .branch_op_i              (branch_unit_data_i.uop.decoded.branch_op),
        .pc_i                     (branch_unit_data_i.uop.decoded.pc),
        .immediate_i              (branch_unit_data_i.uop.decoded.immediate),
        .predicted_next_pc_i      (branch_unit_data_i.uop.decoded.predicted_next_pc),

        .rob_tag_i                (branch_unit_data_i.uop.rob_tag),
        .pdst_i                   (branch_unit_data_i.uop.pdst),
        .has_destination_i        (branch_unit_data_i.uop.has_destination),
        .under_unresolved_branch_i(branch_unit_data_i.uop.under_unresolved_branch),

        // Backend flush bus
        .flush_valid_o            (flush_valid),
        .flush_tag_o              (flush_tag),

        // fb_if branch outputs — backend_top drives these below
        .branch_resolve_valid_o   (br_resolve_valid),
        .branch_mispredict_o      (br_mispredict),
        .branch_result_tag_o      (br_result_tag),
        .branch_result_pc_o       (br_result_pc),

        // Completion arbiter
        .completion_valid_o       (br_completion_valid),
        .completion_ready_i       (br_completion_ready),
        .completion_o             (br_completion_result)
    );

    // Drive the fb_if branch-resolution outputs from backend_top — single owner.
    assign fb_if.branch_resolve_valid   = br_resolve_valid;
    assign fb_if.branch_mispredict      = br_mispredict;
    assign fb_if.branch_result_tag      = br_result_tag;
    assign fb_if.branch_result_pc       = br_result_pc;


    // =========================================================================
    // ALU
    //
    // =========================================================================

    logic alu0_valid, alu0_ready;
    logic alu1_valid, alu1_ready;
    logic alu2_valid, alu2_ready;

    execution_result_t alu0_result;
    execution_result_t alu1_result;
    execution_result_t alu2_result;

    //alu 0

    alu_implementation u_alu0 (
        .clk_i(fb_if.clk_i),
        .rst_ni(fb_if.rst_ni),

        .issue_valid_i(alu0_issue_valid),
        .issue_ready_o(alu0_issue_ready),

        .rs1_data_i(alu0_issue.src1_value),
        .rs2_data_i(alu0_issue.src2_value),

        .alu_op_i(alu0_issue.uop.decoded.alu_op),
        .operand_a_sel_i(alu0_issue.uop.decoded.operand_a_sel),
        .operand_b_sel_i(alu0_issue.uop.decoded.operand_b_sel),

        .pc_i(alu0_issue.uop.decoded.pc),
        .immediate_i(alu0_issue.uop.decoded.immediate),

        .rob_tag_i(alu0_issue.uop.rob_tag),
        .pdst_i(alu0_issue.uop.pdst),
        .has_destination_i(alu0_issue.uop.has_destination),
        .under_unresolved_branch_i(
            alu0_issue.uop.under_unresolved_branch
        ),

        .branch_resolve_valid_i(br_resolve_valid),
        .flush_valid_i(br_mispredict),

        .completion_valid_o(alu0_valid),
        .completion_ready_i(alu0_ready),
        .completion_o(alu0_result)
    );

    //alu 1

    alu_implementation u_alu1 (
        .clk_i(fb_if.clk_i),
        .rst_ni(fb_if.rst_ni),

        .issue_valid_i(alu1_issue_valid),
        .issue_ready_o(alu1_issue_ready),

        .rs1_data_i(alu1_issue.src1_value),
        .rs2_data_i(alu1_issue.src2_value),

        .alu_op_i(alu1_issue.uop.decoded.alu_op),
        .operand_a_sel_i(alu1_issue.uop.decoded.operand_a_sel),
        .operand_b_sel_i(alu1_issue.uop.decoded.operand_b_sel),

        .pc_i(alu1_issue.uop.decoded.pc),
        .immediate_i(alu1_issue.uop.decoded.immediate),

        .rob_tag_i(alu1_issue.uop.rob_tag),
        .pdst_i(alu1_issue.uop.pdst),
        .has_destination_i(alu1_issue.uop.has_destination),
        .under_unresolved_branch_i(
            alu1_issue.uop.under_unresolved_branch
        ),

        .branch_resolve_valid_i(br_resolve_valid),
        .flush_valid_i(br_mispredict),

        .completion_valid_o(alu1_valid),
        .completion_ready_i(alu1_ready),
        .completion_o(alu1_result)
    );

    //alu 2

    alu_implementation u_alu2 (
        .clk_i(fb_if.clk_i),
        .rst_ni(fb_if.rst_ni),

        .issue_valid_i(alu2_issue_valid),
        .issue_ready_o(alu2_issue_ready),

        .rs1_data_i(alu2_issue.src1_value),
        .rs2_data_i(alu2_issue.src2_value),

        .alu_op_i(alu2_issue.uop.decoded.alu_op),
        .operand_a_sel_i(alu2_issue.uop.decoded.operand_a_sel),
        .operand_b_sel_i(alu2_issue.uop.decoded.operand_b_sel),

        .pc_i(alu2_issue.uop.decoded.pc),
        .immediate_i(alu2_issue.uop.decoded.immediate),

        .rob_tag_i(alu2_issue.uop.rob_tag),
        .pdst_i(alu2_issue.uop.pdst),
        .has_destination_i(alu2_issue.uop.has_destination),
        .under_unresolved_branch_i(
            alu2_issue.uop.under_unresolved_branch
        ),

        .branch_resolve_valid_i(br_resolve_valid),
        .flush_valid_i(br_mispredict),

        .completion_valid_o(alu2_valid),
        .completion_ready_i(alu2_ready),
        .completion_o(alu2_result)
    );


    // =========================================================
    // CSR Execution Unit
    // =========================================================

    csr_implementation u_csr (
        .clk_i(fb_if.clk_i),
        .rst_ni(fb_if.rst_ni),

        // Retirement
        .retire_valid_i(fb_if.retire_valid),
        .retire_tag_i(fb_if.retire_tag),

        // Issue Queue
        .issue_valid_i(csr_issue_valid),
        .issue_ready_o(csr_issue_ready),

        .rs1_data_i(csr_issue.src1_value),
        .rs1_arch_i(csr_issue.uop.decoded.rs1),

        .csr_cmd_i(csr_issue.uop.decoded.csr_cmd),
        .csr_uses_immediate_i(
            csr_issue.uop.decoded.csr_uses_immediate
        ),
        .csr_immediate_i(
            csr_issue.uop.decoded.csr_immediate
        ),
        .csr_address_i(csr_issue.uop.decoded.csr_address),

        // Metadata
        .rob_tag_i(csr_issue.uop.rob_tag),
        .pdst_i(csr_issue.uop.pdst),
        .has_destination_i(csr_issue.uop.has_destination),
        .under_unresolved_branch_i(
            csr_issue.uop.under_unresolved_branch
        ),

        // Branch Recovery
        .branch_resolve_valid_i(br_resolve_valid),
        .branch_mispredict_i(br_mispredict),

        // Completion Arbiter
        .completion_valid_o(csr_completion_valid),
        .completion_ready_i(csr_completion_ready),
        .completion_o(csr_completion_result),

        // Accelerator Interface
        .acc_activate_o(acc_if.activate),
        .acc_memory_location_o(acc_if.memory_location),
        .acc_length_o(acc_if.length),
        .acc_done_i(acc_if.done),
        .acc_error_i(acc_if.error)
    );


    // =========================================================================
    // Memory Execution Unit (1-Entry Holding Register)
    // =========================================================================

    memory_execution_unit u_mem_unit (
        .clk_i                    (fb_if.clk_i),
        .rst_ni                   (fb_if.rst_ni),

        // Issue Queue Handshake (Producer Side)
        .issue_valid_i            (lsu_issue_valid),
        .issue_ready_o            (mem_issue_ready),
        .issue_uop_i              (lsu_data_i.uop),
        .src1_value_i             (lsu_data_i.src1_value),
        .src2_value_i             (lsu_data_i.src2_value),

        // ROB Head Tracking & Branch Recovery
        .rob_head_tag_i           (fb_if.rob_head_tag),
        .branch_mispredict_i      (br_mispredict),

        // LSU Interface (backend_memory_if) (Consumer Side)
        .lsu_issue_valid_o        (mem_if.issue_valid),
        .lsu_issue_ready_i        (mem_if.issue_ready),
        .lsu_issue_uop_o          (mem_if.issue_uop),
        .lsu_source_1_o           (mem_if.source_1),
        .lsu_source_2_o           (mem_if.source_2),
        .lsu_rob_head_tag_o       (mem_if.rob_head_tag)
    );


    // =========================================================================
    // LSU completion — bridged from backend_memory_if
    // =========================================================================

    // mem_if.result_ready tells the LSU the arbiter accepted its result.
    // mem_if.result_valid / mem_if.result come from the LSU.
    logic            lsu_ready;

    assign mem_if.result_ready = lsu_ready;


    // =========================================================================
    // Completion Arbiter
    // =========================================================================

    // cdb_valid_0/1 and cdb_result_0/1 declared at the top of the module
    // (before the IQ instantiation that also uses them).

    // PRF write ports (driven from arbiter)
    logic              prf_we_0,    prf_we_1;
    phys_reg_t         prf_waddr_0, prf_waddr_1;
    logic [XLEN-1:0]   prf_wdata_0, prf_wdata_1;

    // Ready-table writeback ports (driven from arbiter)
    logic              rt_wb_valid_0,         rt_wb_valid_1;
    phys_reg_t         rt_wb_pdst_0,          rt_wb_pdst_1;
    logic              rt_wb_under_branch_0,  rt_wb_under_branch_1;

    completion_arb u_completion_arb (
        .branch_mispredict_i      (br_mispredict),

        // ALU 0
        .alu0_valid_i             (alu0_valid),
        .alu0_ready_o             (alu0_ready),
        .alu0_result_i            (alu0_result),

        // ALU 1
        .alu1_valid_i             (alu1_valid),
        .alu1_ready_o             (alu1_ready),
        .alu1_result_i            (alu1_result),

        // ALU 2
        .alu2_valid_i             (alu2_valid),
        .alu2_ready_o             (alu2_ready),
        .alu2_result_i            (alu2_result),

        // Branch/Jump
        .br_valid_i               (br_completion_valid),
        .br_ready_o               (br_completion_ready),
        .br_result_i              (br_completion_result),

        // CSR
        .csr_valid_i              (csr_completion_valid),
        .csr_ready_o              (csr_completion_ready),
        .csr_result_i             (csr_completion_result),

        // LSU
        .lsu_valid_i              (mem_if.result_valid),
        .lsu_ready_o              (lsu_ready),
        .lsu_result_i             (mem_if.result),

        // CDB / completion channels
        .completion_valid_0_o     (cdb_valid_0),
        .completion_0_o           (cdb_result_0),
        .completion_valid_1_o     (cdb_valid_1),
        .completion_1_o           (cdb_result_1),

        // PRF
        .prf_we_0_o               (prf_we_0),
        .prf_waddr_0_o            (prf_waddr_0),
        .prf_wdata_0_o            (prf_wdata_0),
        .prf_we_1_o               (prf_we_1),
        .prf_waddr_1_o            (prf_waddr_1),
        .prf_wdata_1_o            (prf_wdata_1),

        // Ready table writeback
        .rt_wb_valid_0_o          (rt_wb_valid_0),
        .rt_wb_pdst_0_o           (rt_wb_pdst_0),
        .rt_wb_under_branch_0_o   (rt_wb_under_branch_0),
        .rt_wb_valid_1_o          (rt_wb_valid_1),
        .rt_wb_pdst_1_o           (rt_wb_pdst_1),
        .rt_wb_under_branch_1_o   (rt_wb_under_branch_1)
    );

    // CDB -> frontend interface (ROB sees both channels)
    assign fb_if.completion_valid_0 = cdb_valid_0;
    assign fb_if.completion_0       = cdb_result_0;
    assign fb_if.completion_valid_1 = cdb_valid_1;
    assign fb_if.completion_1       = cdb_result_1;
    // CDB -> IQ wakeup is wired directly in the u_uiq instantiation above.


    // =========================================================================
    // Physical Register File
    // =========================================================================

    // PRF read ports — source operands for the two dispatch lanes
    phys_reg_t prf_raddr_0, prf_raddr_1, prf_raddr_2, prf_raddr_3;
    assign prf_raddr_0 = fb_if.dispatch_bundle.lane0.psrc1;
    assign prf_raddr_1 = fb_if.dispatch_bundle.lane0.psrc2;
    assign prf_raddr_2 = fb_if.dispatch_bundle.lane1.psrc1;
    assign prf_raddr_3 = fb_if.dispatch_bundle.lane1.psrc2;

    logic [XLEN-1:0] prf_rdata_0, prf_rdata_1, prf_rdata_2, prf_rdata_3;

    prf u_prf (
        .clk_i     (fb_if.clk_i),
        .rst_ni    (fb_if.rst_ni),

        // Read ports (issue-side)
        .raddr_0_i (prf_raddr_0),
        .rdata_0_o (prf_rdata_0),
        .raddr_1_i (prf_raddr_1),
        .rdata_1_o (prf_rdata_1),
        .raddr_2_i (prf_raddr_2),
        .rdata_2_o (prf_rdata_2),
        .raddr_3_i (prf_raddr_3),
        .rdata_3_o (prf_rdata_3),

        // Write ports (from completion arbiter)
        // Write port 0 has priority inside prf.
        .we_0_i    (prf_we_0),
        .waddr_0_i (prf_waddr_0),
        .wdata_0_i (prf_wdata_0),

        .we_1_i    (prf_we_1),
        .waddr_1_i (prf_waddr_1),
        .wdata_1_i (prf_wdata_1)
    );


    // =========================================================================
    // Ready Table
    // =========================================================================

    // Ready-table query addresses — same psrc addresses as the PRF reads
    phys_reg_t rt_raddr_0, rt_raddr_1, rt_raddr_2, rt_raddr_3;
    assign rt_raddr_0 = fb_if.dispatch_bundle.lane0.psrc1;
    assign rt_raddr_1 = fb_if.dispatch_bundle.lane0.psrc2;
    assign rt_raddr_2 = fb_if.dispatch_bundle.lane1.psrc1;
    assign rt_raddr_3 = fb_if.dispatch_bundle.lane1.psrc2;

    logic rt_rready_0, rt_rready_1, rt_rready_2, rt_rready_3;
    logic [PHYS_REG_COUNT-1:0] rt_ready_vec;

    ready_table u_ready_table (
        .clk_i                (fb_if.clk_i),
        .rst_ni               (fb_if.rst_ni),

        // Dispatch: IQ drives these — only accepted lanes clear ready bits
        .dispatch_valid_0_i   (iq_rt_we_0),
        .has_dest_0_i         (iq_rt_has_dest_0),
        .pdst_0_i             (iq_rt_pdst_0),

        .dispatch_valid_1_i   (iq_rt_we_1),
        .has_dest_1_i         (iq_rt_has_dest_1),
        .pdst_1_i             (iq_rt_pdst_1),

        // Writeback: mark destination registers ready
        .wb_valid_0_i         (rt_wb_valid_0),
        .wb_pdst_0_i          (rt_wb_pdst_0),
        .wb_under_branch_0_i  (rt_wb_under_branch_0),

        .wb_valid_1_i         (rt_wb_valid_1),
        .wb_pdst_1_i          (rt_wb_pdst_1),
        .wb_under_branch_1_i  (rt_wb_under_branch_1),

        .branch_mispredict_i  (br_mispredict),

        // IQ query ports
        .raddr_0_i            (rt_raddr_0),
        .rready_0_o           (rt_rready_0),
        .raddr_1_i            (rt_raddr_1),
        .rready_1_o           (rt_rready_1),
        .raddr_2_i            (rt_raddr_2),
        .rready_2_o           (rt_rready_2),
        .raddr_3_i            (rt_raddr_3),
        .rready_3_o           (rt_rready_3),

        .ready_table_comb_o   (rt_ready_vec)
    );


    // =========================================================================
    // ROB head passthrough (frontend -> memory_execution_unit -> backend_memory_if)
    //
    // mem_if.rob_head_tag is driven via u_mem_unit from fb_if.rob_head_tag.
    // =========================================================================

endmodule
