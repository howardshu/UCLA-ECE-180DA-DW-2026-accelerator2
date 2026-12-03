// prf file + read/write ports
// 4 combinational reads, 2 sequential writes
// write port 0 has priority over write port 1
// if we read from a register we are writing to we pass that data directly

module prf
    import rv32_ooo_pkg::*;
(
    input  logic clk_i,
    input  logic rst_ni,

    input  phys_reg_t       raddr_0_i,
    output logic [XLEN-1:0] rdata_0_o,

    input  phys_reg_t       raddr_1_i,
    output logic [XLEN-1:0] rdata_1_o,

    input  phys_reg_t       raddr_2_i,
    output logic [XLEN-1:0] rdata_2_o,

    input  phys_reg_t       raddr_3_i,
    output logic [XLEN-1:0] rdata_3_o,

    // execution unit write port
    input  logic            we_0_i,
    input  phys_reg_t       waddr_0_i,
    input  logic [XLEN-1:0] wdata_0_i,

    // memory unit write port
    input  logic            we_1_i,
    input  phys_reg_t       waddr_1_i,
    input  logic [XLEN-1:0] wdata_1_i
);

    // the physical register file
    logic [XLEN-1:0] regs_q [PHYS_REG_COUNT];

    // sequential writes
    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            for (int unsigned i = 0; i < PHYS_REG_COUNT; i++) begin
                regs_q[i] <= '0;
            end
        end else begin
            if (we_1_i && (waddr_1_i != '0)) begin
                regs_q[waddr_1_i] <= wdata_1_i;
            end

            // write 0 has priority over write 1 on collision
            if (we_0_i && (waddr_0_i != '0)) begin
                regs_q[waddr_0_i] <= wdata_0_i;
            end
        end
    end

    // combination reads + bypass
    function automatic logic [XLEN-1:0] read_rf(input phys_reg_t raddr);
        if (raddr == '0) begin
            read_rf = '0;
        end else if (we_0_i && (waddr_0_i == raddr)) begin
            // write 0 has priority over write 1
            read_rf = wdata_0_i;
        end else if (we_1_i && (waddr_1_i == raddr)) begin
            read_rf = wdata_1_i;
        end else begin
            read_rf = regs_q[raddr];
        end
    endfunction

    assign rdata_0_o = read_rf(raddr_0_i);
    assign rdata_1_o = read_rf(raddr_1_i);
    assign rdata_2_o = read_rf(raddr_2_i);
    assign rdata_3_o = read_rf(raddr_3_i);

endmodule

