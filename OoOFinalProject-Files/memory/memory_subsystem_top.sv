module memory_subsystem_top
    import rv32_ooo_pkg::*;
    import mem_pkg::*;
#(
    parameter bit STORE_AT_ROB_HEAD = 1'b1,
    parameter bit ENABLE_FORWARDING = 1'b1,
    parameter int unsigned MAX_WB_RETRIES = 2,
    parameter int unsigned DRAIN_TIMEOUT_CYCLES = 4096 // zero disables the watchdog
) (
    input logic clk_i,
    input logic rst_ni,

    backend_memory_if.memory backend_if,
    data_memory_if.client    main_mem_if,

    output logic misaligned_o, // sticky: misaligned access seen
    output logic mem_error_o,  // sticky: main-memory error seen
    input  logic quiesce_i = 1'b0,  // hold high while draining accepted operations
    output logic drained_o,         // subsystem idle; check the arbiter separately
    output logic force_reset_req_o, // sticky: reset subsystem and memory controller together
    output logic mem_fatal_o        // sticky: writeback retries exhausted
);

    backend_memory_if lsu_backend_if ();
    // LSU <-> L1 uses the shared word-level interface type.
    data_memory_if lsu_l1_if ();

    // L1 <-> L2 line port
    logic        l2_req_valid, l2_req_ready, l2_resp_valid, l2_resp_ready;
    l1_l2_req_t  l2_req;
    l2_l1_resp_t l2_resp;

    logic stop_issue, subsystem_idle;
    localparam int DRAIN_COUNT_W = DRAIN_TIMEOUT_CYCLES < 2 ? 1 : $clog2(DRAIN_TIMEOUT_CYCLES);
    logic [DRAIN_COUNT_W-1:0] drain_count_q;

    // Hold new backend issues while letting accepted operations and their
    // results finish. In particular, L2 can be busy after the LSU result.
    assign stop_issue = quiesce_i || force_reset_req_o || mem_fatal_o;
    assign lsu_backend_if.issue_valid  = backend_if.issue_valid && !stop_issue;
    assign lsu_backend_if.issue_uop    = backend_if.issue_uop;
    assign lsu_backend_if.source_1     = backend_if.source_1;
    assign lsu_backend_if.source_2     = backend_if.source_2;
    assign lsu_backend_if.rob_head_tag = backend_if.rob_head_tag;
    assign lsu_backend_if.result_ready = backend_if.result_ready;
    assign backend_if.issue_ready      = lsu_backend_if.issue_ready && !stop_issue;
    assign backend_if.result_valid     = lsu_backend_if.result_valid;
    assign backend_if.result           = lsu_backend_if.result;
    assign backend_if.busy             = lsu_backend_if.busy;

    assign subsystem_idle = !lsu_backend_if.busy && lsu_l1_if.request_ready && l2_req_ready;
    assign drained_o = rst_ni && quiesce_i && subsystem_idle && !force_reset_req_o;

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            drain_count_q     <= '0;
            force_reset_req_o <= 1'b0;
        end else if (!quiesce_i || subsystem_idle) begin
            drain_count_q <= '0;
        end else if (DRAIN_TIMEOUT_CYCLES != 0 && !force_reset_req_o) begin
            if (drain_count_q == DRAIN_COUNT_W'(DRAIN_TIMEOUT_CYCLES - 1))
                force_reset_req_o <= 1'b1;
            else
                drain_count_q <= drain_count_q + 1'b1;
        end
    end

    lsu #(
        .STORE_AT_ROB_HEAD (STORE_AT_ROB_HEAD),
        .ENABLE_FORWARDING (ENABLE_FORWARDING)
    ) u_lsu (
        .clk_i        (clk_i),
        .rst_ni       (rst_ni),
        .be_if        (lsu_backend_if),
        .dmem_if      (lsu_l1_if),
        .misaligned_o (misaligned_o)
    );

    l1_cache u_l1 (
        .clk_i           (clk_i),
        .rst_ni          (rst_ni),
        .lsu_if          (lsu_l1_if),
        .l2_req_valid_o  (l2_req_valid),
        .l2_req_ready_i  (l2_req_ready),
        .l2_req_o        (l2_req),
        .l2_resp_valid_i (l2_resp_valid),
        .l2_resp_ready_o (l2_resp_ready),
        .l2_resp_i       (l2_resp)
    );

    l2_cache #(
        .MAX_WB_RETRIES  (MAX_WB_RETRIES)
    ) u_l2 (
        .clk_i           (clk_i),
        .rst_ni          (rst_ni),
        .l1_req_valid_i  (l2_req_valid),
        .l1_req_ready_o  (l2_req_ready),
        .l1_req_i        (l2_req),
        .l1_resp_valid_o (l2_resp_valid),
        .l1_resp_ready_i (l2_resp_ready),
        .l1_resp_o       (l2_resp),
        .mem_if          (main_mem_if),
        .mem_error_o     (mem_error_o),
        .mem_fatal_o     (mem_fatal_o)
    );

endmodule
