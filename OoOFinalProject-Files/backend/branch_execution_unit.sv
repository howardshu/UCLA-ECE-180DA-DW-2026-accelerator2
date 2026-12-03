//Branch evaluation and target calculation

module branch_execution_unit
    import rv32_ooo_pkg::*;
(
    input logic [XLEN-1:0] rs1_data_i, // first source register data
    input logic [XLEN-1:0] rs2_data_i, // second source register data
    input branch_op_e branch_op_i, // branch operation type
    input logic [XLEN-1:0] pc_i, // current program counter
    input logic [XLEN-1:0] immediate_i, // immediate offset for branch target

    output logic branch_taken_o, // indicates if the branch is taken
    output logic [XLEN-1:0] branch_target_o, // calculated branch target address
    output logic [XLEN-1:0] actual_next_pc_o, // actual next program counter
    output logic [XLEN-1:0] link_value_o // return address for jumps
);

    always_comb begin
        branch_taken_o = 1'b0;

        // Determine whether the branch is taken
        case (branch_op_i)
            BR_BEQ:  branch_taken_o = (rs1_data_i == rs2_data_i); // branch if equal
            BR_BNE:  branch_taken_o = (rs1_data_i != rs2_data_i); // branch if not equal
            BR_BLT:  branch_taken_o =
                          ($signed(rs1_data_i) < $signed(rs2_data_i)); // branch if less than
            BR_BGE:  branch_taken_o =
                          ($signed(rs1_data_i) >= $signed(rs2_data_i)); // branch if greater than or equal
            BR_BLTU: branch_taken_o = (rs1_data_i < rs2_data_i); // branch if less than unsigned
            BR_BGEU: branch_taken_o = (rs1_data_i >= rs2_data_i); // branch if greater than or equal unsigned

            BR_JAL:  branch_taken_o = 1'b1; // unconditional jump and link
            BR_JALR: branch_taken_o = 1'b1; // jump and link register

            default: branch_taken_o = 1'b0;
        endcase

        branch_target_o = pc_i + immediate_i; // calculate branch target for most branch types

        if (branch_op_i == BR_JALR)
            branch_target_o =
                (rs1_data_i + immediate_i) & 32'hFFFF_FFFE; // calculate branch target for JALR, ensuring LSB is 0

        // Calculate actual next PC
        actual_next_pc_o = pc_i + 32'd4; // default next PC is the current PC plus 4

        if (branch_taken_o)
            actual_next_pc_o = branch_target_o; // if branch is taken, next PC is the branch target

        // Return address for jumps
        link_value_o = pc_i + 32'd4; // return address for jumps is the current PC plus 4
    end

endmodule
