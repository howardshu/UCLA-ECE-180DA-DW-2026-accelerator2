//The Sleeve for ALU

module alu_implementation
    import rv32_ooo_pkg::*;
(
    input logic clk_i,
    input logic rst_ni,

    // From issue queue
    input  logic issue_valid_i,
    output logic issue_ready_o,

    // Source register values
    input logic [XLEN-1:0] rs1_data_i,
    input logic [XLEN-1:0] rs2_data_i,

    // ALU operation and operand selection
    input alu_op_e alu_op_i,
    input operand_a_sel_e operand_a_sel_i,
    input operand_b_sel_e operand_b_sel_i,

    input logic [XLEN-1:0] pc_i,
    input logic [XLEN-1:0] immediate_i,

    // Instruction metadata
    input rob_tag_t rob_tag_i,
    input phys_reg_t pdst_i,
    input logic has_destination_i,
    input logic under_unresolved_branch_i,

    // Branch recovery
    input logic flush_valid_i,
    input logic branch_resolve_valid_i,

    // To completion arbiter
    output logic completion_valid_o,
    input  logic completion_ready_i,
    output execution_result_t completion_o
);

    // ---------------------------------------------------------
    // ALU Operand Selection
    // ---------------------------------------------------------

    logic [XLEN-1:0] alu_a;
    logic [XLEN-1:0] alu_b;
    logic [XLEN-1:0] alu_result;

    always_comb begin
        case (operand_a_sel_i)
            OPA_ZERO: alu_a = '0;
            OPA_RS1:  alu_a = rs1_data_i;
            OPA_PC:   alu_a = pc_i;
            default:  alu_a = '0;
        endcase

        case (operand_b_sel_i)
            OPB_ZERO: alu_b = '0;
            OPB_RS2:  alu_b = rs2_data_i;
            OPB_IMM:  alu_b = immediate_i;
            OPB_FOUR: alu_b = 32'd4;
            default:  alu_b = '0;
        endcase
    end

    // ---------------------------------------------------------
    // Combinational ALU
    // ---------------------------------------------------------

    alu u_alu (
        .a      (alu_a),
        .b      (alu_b),
        .op     (alu_op_i),
        .result (alu_result)
    );

    // ---------------------------------------------------------
    // Completion Storage
    // ---------------------------------------------------------

    logic completion_pending_q;
    execution_result_t completion_q;
    execution_result_t new_completion;

    logic issue_fire;

    // Can accept a new instruction if the buffer is empty
    // or the previous completion is being accepted.
    assign issue_ready_o =
        rst_ni &&
        !flush_valid_i &&
        (!completion_pending_q || completion_ready_i);

    assign issue_fire = issue_valid_i && issue_ready_o;

    // Build completion information
    always_comb begin
        new_completion = '0;

        new_completion.rob_tag = rob_tag_i;

        new_completion.writeback_valid =
            has_destination_i && (pdst_i != '0);

        new_completion.writeback_pdst = pdst_i;
        new_completion.value = alu_result;

        new_completion.under_unresolved_branch =
            under_unresolved_branch_i;
    end

    // ---------------------------------------------------------
    // Sequential Completion Buffer
    // ---------------------------------------------------------

    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            completion_pending_q <= 1'b0;
            completion_q <= '0;
        end
        else begin

            // Discard wrong-path completion on mispredict
            if (flush_valid_i &&
                completion_pending_q &&
                completion_q.under_unresolved_branch) begin

                completion_pending_q <= 1'b0;

            end
            else if (issue_fire) begin

                // Capture new ALU result
                completion_q <= new_completion;
                completion_pending_q <= 1'b1;

            end
            else if (completion_pending_q &&
                     completion_ready_i) begin

                // Completion accepted by arbiter
                completion_pending_q <= 1'b0;
            end
            else if (branch_resolve_valid_i && !flush_valid_i && completion_pending_q) begin
                completion_q.under_unresolved_branch <= 1'b0;
            end
        end
    end

    // ---------------------------------------------------------
    // Completion Outputs
    // ---------------------------------------------------------

    // Suppress wrong-path completion immediately on flush
    assign completion_valid_o =
        completion_pending_q &&
        !(flush_valid_i &&
          completion_q.under_unresolved_branch);

    assign completion_o = completion_q;

endmodule
