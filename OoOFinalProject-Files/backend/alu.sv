// ALU module implementation for Integer arithmetic, logic, shifts, comparisons

module alu
    import rv32_ooo_pkg::*;
(
    input logic [31:0] a,
    input logic [31:0] b,
    input alu_op_e op,
    output logic [31:0] result
);

always_comb begin
    result = 32'b0; // Default result

    case (op)
        ALU_ADD:    result = a + b; // Addition
        ALU_SUB:    result = a - b; // Subtraction
        ALU_SLL:    result = a << b[4:0]; // Shift left logical
        ALU_SLT:  result = {31'b0, ($signed(a) < $signed(b))}; // Set less than (signed)
        ALU_SLTU: result = {31'b0, (a < b)}; // Set less than (unsigned)
        ALU_XOR:    result = a ^ b; // Bitwise XOR
        ALU_SRL:    result = a >> b[4:0]; // Shift right logical
        ALU_SRA:    result = $signed(a) >>> b[4:0]; // Shift right arithmetic
        ALU_OR:     result = a | b; // Bitwise OR
        ALU_AND:    result = a & b; // Bitwise AND
        ALU_PASS_A: result = a; // Pass A
        ALU_PASS_B: result = b; // Pass B

        default: result = 32'b0;
    endcase
end

endmodule
