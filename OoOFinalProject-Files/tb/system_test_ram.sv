// 4KiB simulation RAM
// stalls each request for one cycle, honors byte enables, and holds each response until the client accepts it
module system_test_ram (
    input logic clk_i,
    input logic rst_ni,
    data_memory_if.server bus
);
    typedef enum logic [1:0] {IDLE, ACCEPT, DELAY, RESPOND} state_t;
    state_t state_q;
    logic [31:0] words [0:1023];
    logic [9:0] word_index;

    // Give every word a known value so an incorrect refill address is visible.
    initial foreach (words[i]) words[i] = 32'hCAFE_0000 | (32'(i) << 2);

    assign word_index = bus.address[11:2];
    assign bus.request_ready = (state_q == ACCEPT);
    assign bus.response_valid = (state_q == RESPOND);

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            state_q       <= IDLE;
            bus.read_data <= '0;
            bus.error     <= 1'b0;
        end else begin
            case (state_q)
                // Wait one cycle before accepting each request.
                IDLE: if (bus.request_valid) state_q <= ACCEPT;
                ACCEPT: if (bus.request_valid) begin
                    bus.read_data <= '0;
                    bus.error <= 1'b0;
                    if (bus.address[1:0] != 2'b00 || bus.address >= 32'h1000) begin
                        bus.error <= 1'b1;
                    end else if (bus.write) begin
                        for (int b = 0; b < 4; b++)
                            if (bus.byte_enable[b])
                                words[word_index][8*b +: 8] <= bus.write_data[8*b +: 8];
                    end else begin
                        bus.read_data <= words[word_index];
                    end
                    state_q <= DELAY;
                end
                DELAY: state_q <= RESPOND;
                RESPOND: if (bus.response_ready) state_q <= IDLE;
                default: state_q <= IDLE;
            endcase
        end
    end
endmodule