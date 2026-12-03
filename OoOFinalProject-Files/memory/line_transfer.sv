module line_transfer
    import rv32_ooo_pkg::*;
    import mem_pkg::*;
(
    input logic clk_i,
    input logic rst_ni,

    input logic       start_i,
    input logic       write_i,
    input line_addr_t line_i,
    input line_data_t wdata_i,

    output logic       busy_o,
    output logic       done_o,
    output line_data_t rdata_o,
    output logic       error_o,

    data_memory_if.client mem_if
);

    typedef enum logic [1:0] {X_IDLE, X_REQ, X_RESP, X_DONE} xfer_state_e;

    xfer_state_e state_q;
    logic        write_q;
    line_addr_t  line_q;
    line_data_t  wdata_q;
    line_data_t  rdata_q;
    word_off_t   beat_q;
    logic        err_q;

    assign mem_if.request_valid  = (state_q == X_REQ);
    assign mem_if.write          = write_q;
    assign mem_if.address        = {line_q, beat_q, {BYTE_OFF_W{1'b0}}};
    assign mem_if.write_data     = wdata_q[beat_q];
    assign mem_if.byte_enable    = write_q ? '1 : '0;
    assign mem_if.response_ready = (state_q == X_RESP);

    assign busy_o  = (state_q != X_IDLE);
    assign done_o  = (state_q == X_DONE);
    assign rdata_o = rdata_q;
    assign error_o = err_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            state_q <= X_IDLE;
            write_q <= 1'b0;
            line_q  <= '0;
            wdata_q <= '0;
            rdata_q <= '0;
            beat_q  <= '0;
            err_q   <= 1'b0;
        end else begin
            case (state_q)
                X_IDLE: begin
                    if (start_i) begin
                        write_q <= write_i;
                        line_q  <= line_i;
                        wdata_q <= wdata_i;
                        rdata_q <= '0;
                        beat_q  <= '0;
                        err_q   <= 1'b0;
                        state_q <= X_REQ;
                    end
                end
                X_REQ: begin
                    if (mem_if.request_ready) state_q <= X_RESP;
                end
                X_RESP: begin
                    if (mem_if.response_valid) begin
                        if (mem_if.error) begin
                            err_q   <= 1'b1;
                            state_q <= X_DONE;
                        end else begin
                            if (!write_q) rdata_q[beat_q] <= mem_if.read_data;
                            if (beat_q == word_off_t'(WORDS_PER_LINE - 1)) begin
                                state_q <= X_DONE;
                            end else begin
                                beat_q  <= beat_q + 1'b1;
                                state_q <= X_REQ;
                            end
                        end
                    end
                end
                X_DONE: state_q <= X_IDLE;
                default: state_q <= X_IDLE;
            endcase
        end
    end

endmodule
