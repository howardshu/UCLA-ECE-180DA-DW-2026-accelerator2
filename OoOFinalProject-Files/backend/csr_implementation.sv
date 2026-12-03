module csr_implementation
    import rv32_ooo_pkg::*;
    import accelerator_pkg::*;
(
    input logic clk_i, rst_ni,

    // Retirement
    input logic     retire_valid_i,
    input rob_tag_t retire_tag_i,

    // Issue Queue
    input  logic issue_valid_i,
    output logic issue_ready_o,

    input logic [XLEN-1:0] rs1_data_i,
    input arch_reg_t rs1_arch_i,
    input csr_cmd_e csr_cmd_i,
    input logic csr_uses_immediate_i,
    input logic [4:0] csr_immediate_i,
    input logic [11:0] csr_address_i,

    // Instruction metadata
    input rob_tag_t rob_tag_i,
    input phys_reg_t pdst_i,
    input logic has_destination_i,
    input logic under_unresolved_branch_i,

    // Branch recovery
    input logic branch_resolve_valid_i,
    input logic branch_mispredict_i,

    // Completion Arbiter
    output logic completion_valid_o,
    input logic completion_ready_i,
    output execution_result_t completion_o,

    // Accelerator
    output logic acc_activate_o,
    output logic [31:0] acc_memory_location_o,
    output logic [31:0] acc_length_o,
    input logic acc_done_i,
    input logic acc_error_i
);

    // CSR registers
    logic activate_q, error_q;
    logic start_pending_q;
    logic activate_pending_retire_q;
    rob_tag_t activate_rob_tag_q;
    logic activate_under_branch_q;
    logic [31:0] memory_q, length_q;

    assign acc_activate_o = activate_q;
    assign acc_memory_location_o = memory_q;
    assign acc_length_o = length_q;

    // CSR read / modify / write
    logic [31:0] old_value, source, new_value;
    logic csr_write;

    always_comb begin
        case (csr_address_i)
            CSR_ACC_ACTIVATE:
                old_value = {30'b0, error_q,
                             (activate_q | start_pending_q | activate_pending_retire_q)};
            CSR_ACC_MEMORY_LOCATION:
                old_value = memory_q;
            CSR_ACC_LENGTH:
                old_value = length_q;
            default:
                old_value = '0;
        endcase

        source = csr_uses_immediate_i ?
                 {27'b0, csr_immediate_i} : rs1_data_i;

        new_value = old_value;
        csr_write = 1'b0;

        case (csr_cmd_i)
            CSR_RW: begin
                new_value = source;
                csr_write = 1'b1;
            end
            CSR_RS: begin
                new_value = old_value | source;
                csr_write = csr_uses_immediate_i ?
                            (csr_immediate_i != 0) :
                            (rs1_arch_i != 0);
            end
            CSR_RC: begin
                new_value = old_value & ~source;
                csr_write = csr_uses_immediate_i ?
                            (csr_immediate_i != 0) :
                            (rs1_arch_i != 0);
            end
            default: ;
        endcase
    end

    // Completion buffer
    logic pending_q, issue_fire;
    execution_result_t completion_q, new_completion;

    assign issue_ready_o = rst_ni &&
                           !branch_mispredict_i &&
                           (!pending_q || completion_ready_i);

    assign issue_fire = issue_valid_i && issue_ready_o;

    always_comb begin
        new_completion = '0;
        new_completion.rob_tag = rob_tag_i;
        new_completion.writeback_valid =
            has_destination_i && (pdst_i != 0);
        new_completion.writeback_pdst = pdst_i;
        new_completion.value = old_value;
        new_completion.under_unresolved_branch =
            under_unresolved_branch_i;
    end

    // Sequential logic
    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            activate_q <= 0;
            error_q <= 0;
            start_pending_q <= 0;
            activate_pending_retire_q <= 0;
            activate_rob_tag_q <= '0;
            activate_under_branch_q <= 0;
            memory_q <= 0;
            length_q <= 0;
            pending_q <= 0;
            completion_q <= '0;
        end else begin

            // Accelerator finishes job
            if (activate_q && acc_done_i) begin
                activate_q <= 0;
                if (acc_error_i)
                    error_q <= 1;
            end

            // Wait for old done to clear before restarting
            if (start_pending_q && !acc_done_i) begin
                activate_q <= 1;
                start_pending_q <= 0;
            end

            // Retirement gating for accelerator activation
            if (branch_mispredict_i && activate_pending_retire_q &&
                activate_under_branch_q) begin
                activate_pending_retire_q <= 1'b0;
            end else if (retire_valid_i && activate_pending_retire_q &&
                         (retire_tag_i == activate_rob_tag_q)) begin
                activate_pending_retire_q <= 1'b0;
                if (acc_done_i) begin
                    start_pending_q <= 1'b1;
                end else begin
                    activate_q <= 1'b1;
                end
            end else if (branch_resolve_valid_i && !branch_mispredict_i &&
                         activate_pending_retire_q) begin
                activate_under_branch_q <= 1'b0;
            end

            // Accepted CSR operation
            if (issue_fire && csr_write) begin
                case (csr_address_i)
                    CSR_ACC_ACTIVATE: begin
                        if (!activate_q && !start_pending_q && !activate_pending_retire_q) begin
                            error_q <= 0;
                            if (new_value[0]) begin
                                activate_pending_retire_q <= 1'b1;
                                activate_rob_tag_q <= rob_tag_i;
                                activate_under_branch_q <= under_unresolved_branch_i;
                            end
                        end
                    end

                    CSR_ACC_MEMORY_LOCATION:
                        memory_q <= new_value;

                    CSR_ACC_LENGTH:
                        length_q <= new_value;

                    default: ;
                endcase
            end

            // Completion handshake and recovery
            if (branch_mispredict_i && pending_q &&
                completion_q.under_unresolved_branch)
                pending_q <= 0;
            else if (issue_fire) begin
                completion_q <= new_completion;
                pending_q <= 1;
            end
            else if (pending_q && completion_ready_i)
                pending_q <= 0;
            else if (branch_resolve_valid_i &&
                     !branch_mispredict_i && pending_q)
                completion_q.under_unresolved_branch <= 0;
        end
    end

    assign completion_valid_o =
        pending_q &&
        !(branch_mispredict_i &&
          completion_q.under_unresolved_branch);

    assign completion_o = completion_q;

endmodule
