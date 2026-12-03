// MNIST CNN accelerator top level. Port list matches tb/tb_accelerator.sv in
// the course repo; do not rename ports.
//
//   csr  : activate / memory_location / length in, done / error out
//   xmem : external IMG, WGT, PARAM (read-only, owned by the testbench)
//   dbg  : read access to the internal ACT_A, ACT_B and RES memories
//
// Dataflow (one engine active at a time, chosen by the controller's layer).
// ACT_A and ACT_B hold one 24-bit word per pixel, lane c = channel c, so a
// tensor's HWC byte b is word b/3, lane b%3. Pooling is fused into the
// 75-multiplier convolution engine (acc_conv75):
//
//   conv1 : IMG   -> ACT_B   (p1, 144 words; a1 is never stored)
//   conv2 : ACT_B -> ACT_A   (a2,  64 words)
//                 -> ACT_B   (p2,  16 words, copied over p1 after conv2 ends)
//   fc    : ACT_B -> RES     (10 logits + argmax); controller then writes MAGIC
//
// After a job, a2 is in ACT_A and p2 in ACT_B, where the course testbench
// reads them. The debug port keeps byte addressing: it translates a byte
// address into a word and a lane.
//
// Every read port seen by the engines and the controller has exactly one
// cycle of latency, whichever cnn_ext_mem mode is used: with an asynchronous
// external memory (REGISTERED_READ = 0) this module registers the read data;
// with a synchronous one it passes it through. XMEM_REGISTERED_READ must match
// the cnn_ext_mem REGISTERED_READ parameter.

module accelerator_top
    import accelerator_cnn_pkg::*;
    import acc_internal_pkg::*;
#(
    parameter bit          XMEM_REGISTERED_READ = 1'b0,
    parameter int unsigned STALL_SEED           = 0     // test only: 0 = no stalls
) (
    input  logic        clk_i,
    input  logic        rst_ni,

    csr_accelerator_if.accelerator csr,
    cnn_mem_if.accelerator         xmem,
    acc_debug_if.accelerator       dbg,

    output logic        dbg_busy_o,
    output logic [31:0] dbg_cycles_o
);

    // ----- Controller -----
    layer_e                 layer;
    logic                   start, engine_done;
    logic [IMG_ADDR_W-1:0]  img_base;
    logic [4:0]             shift1, shift2;
    acc_t                   conv1_bias [C1_OC];
    acc_t                   conv2_bias [C2_OC];
    acc_t                   fc_bias    [FC_O];
    logic                   ctl_res_we;
    logic [RES_ADDR_W-1:0]  ctl_res_addr;
    logic [31:0]            ctl_res_wdata;
    logic [31:0]            par_rdata;

    acc_controller u_ctrl (
        .clk_i             (clk_i),
        .rst_ni            (rst_ni),
        .activate_i        (csr.activate),
        .memory_location_i (csr.memory_location),
        .length_i          (csr.length),
        .done_o            (csr.done),
        .error_o           (csr.error),
        .par_addr_o        (xmem.par_addr),
        .par_rdata_i       (par_rdata),
        .layer_o           (layer),
        .start_o           (start),
        .engine_done_i     (engine_done),
        .img_base_o        (img_base),
        .shift1_o          (shift1),
        .shift2_o          (shift2),
        .conv1_bias_o      (conv1_bias),
        .conv2_bias_o      (conv2_bias),
        .fc_bias_o         (fc_bias),
        .res_we_o          (ctl_res_we),
        .res_addr_o        (ctl_res_addr),
        .res_wdata_o       (ctl_res_wdata),
        .busy_o            (dbg_busy_o),
        .cycles_o          (dbg_cycles_o)
    );


    // ----- External Read Latency -> One Cycle -----
    act_t img_rdata;
    wgt_t wgt_rdata;

    if (XMEM_REGISTERED_READ) begin : g_xmem_sync
        assign img_rdata = xmem.img_rdata;
        assign wgt_rdata = xmem.wgt_rdata;
        assign par_rdata = xmem.par_rdata;
    end else begin : g_xmem_async
        always_ff @(posedge clk_i) begin
            img_rdata <= xmem.img_rdata;
            wgt_rdata <= xmem.wgt_rdata;
            par_rdata <= xmem.par_rdata;
        end
    end


    // ----- Internal Memories (24-bit words) -----
    logic                     act_a_we, act_b_we, res_we;
    logic [ACT_A_WADDR_W-1:0] act_a_addr;
    logic [ACT_B_WADDR_W-1:0] act_b_addr;
    logic [RES_ADDR_W-1:0]    res_addr;
    act_word_t                act_a_wdata, act_b_wdata, act_b_rdata;
    act_word_t                act_a_dbg, act_b_dbg;
    logic [31:0]              res_wdata, res_rdata;
    logic [31:0]              res_dbg;

    // Debug byte address -> word and lane, with one divider shared by both
    // banks. The address is first masked to the selected bank's byte range
    // (2048 for ACT_A, 512 for ACT_B), so ACT_B addresses above 511 alias
    // exactly as a byte RAM would.
    logic [ACT_A_ADDR_W-1:0]  dbg_byte;
    logic [ACT_A_WADDR_W-1:0] dbg_word;
    logic [1:0]               dbg_lane;
    assign dbg_byte = (dbg.sel == MEM_ACT_B) ? ACT_A_ADDR_W'(dbg.addr[ACT_B_ADDR_W-1:0])
                                             : dbg.addr[ACT_A_ADDR_W-1:0];
    assign dbg_word = byte_to_word(11'(dbg_byte));
    assign dbg_lane = byte_to_lane(11'(dbg_byte));

    // ACT_A port A is write-only: conv2 writes a2; only the debug port reads.
    act_word_t act_a_rdata_unused;

    acc_ram #(.WIDTH(ACT_WORD_W), .DEPTH(ACT_A_WORDS)) u_act_a (
        .clk_i     (clk_i),
        .a_we_i    (act_a_we),
        .a_addr_i  (act_a_addr),
        .a_wdata_i (act_a_wdata),
        .a_rdata_o (act_a_rdata_unused),
        .b_addr_i  (dbg_word),
        .b_rdata_o (act_a_dbg)
    );

    acc_ram #(.WIDTH(ACT_WORD_W), .DEPTH(ACT_B_WORDS)) u_act_b (
        .clk_i     (clk_i),
        .a_we_i    (act_b_we),
        .a_addr_i  (act_b_addr),
        .a_wdata_i (act_b_wdata),
        .a_rdata_o (act_b_rdata),
        .b_addr_i  (ACT_B_WADDR_W'(dbg_word)),
        .b_rdata_o (act_b_dbg)
    );

    acc_ram #(.WIDTH(32), .DEPTH(RES_WORDS)) u_res (
        .clk_i     (clk_i),
        .a_we_i    (res_we),
        .a_addr_i  (res_addr),
        .a_wdata_i (res_wdata),
        .a_rdata_o (res_rdata),
        .b_addr_i  (dbg.addr[RES_ADDR_W-1:0]),
        .b_rdata_o (res_dbg)
    );


    // ----- Engines -----
    logic                     conv_start, fc_start, conv_done, fc_done;
    logic                     is_conv1, is_conv2;
    acc_t                     conv_bias [C1_OC];
    logic [IMG_ADDR_W-1:0]    conv_img_addr;
    logic [WGT_ADDR_W-1:0]    conv_wgt_addr, fc_wgt_addr;
    logic                     conv_wgt_busy, fc_weights_ready, fc_prefetch_enable;
    logic                     conv_actb_we, conv_acta_we;
    logic [ACT_B_WADDR_W-1:0] conv_actb_addr, fc_src_addr;
    logic [ACT_A_WADDR_W-1:0] conv_acta_addr;
    act_word_t                conv_actb_wdata, conv_acta_wdata;
    logic                     conv_rq_valid;
    act_t                     conv_rq_data [C1_OC];
    logic                     fc_res_we;
    logic [RES_ADDR_W-1:0]    fc_res_addr;
    logic [31:0]              fc_res_wdata;

    // Test-only source stalls for acc_conv75 (tb_team drives this through
    // STALL_SEED); always 0 in the real design.
    logic                     conv_stall;

    if (STALL_SEED != 0) begin : g_stall
        logic [15:0] lfsr_q;
        always_ff @(posedge clk_i or negedge rst_ni) begin
            if (!rst_ni) lfsr_q <= 16'(STALL_SEED);
            else         lfsr_q <= {lfsr_q[14:0], lfsr_q[15] ^ lfsr_q[13] ^ lfsr_q[12] ^ lfsr_q[10]};
        end
        assign conv_stall = lfsr_q[0] & lfsr_q[5];   // about one cycle in four
    end else begin : g_no_stall
        assign conv_stall = 1'b0;
    end

    assign is_conv1   = (layer == L_CONV1);
    assign is_conv2   = (layer == L_CONV2);
    assign conv_start = start && (is_conv1 || is_conv2);
    assign fc_start   = start && (layer == L_FC);
    always_comb begin
        for (int i = 0; i < C1_OC; i++) begin
            conv_bias[i] = is_conv2 ? conv2_bias[i] : conv1_bias[i];
        end
    end

    acc_conv75 u_conv (
        .clk_i          (clk_i),
        .rst_ni         (rst_ni),
        .start_i        (conv_start),
        .done_o         (conv_done),
        .conv2_i        (is_conv2),
        .cfg_img_base_i (img_base),
        .cfg_shift_i    (is_conv2 ? shift2 : shift1),
        .cfg_bias_i     (conv_bias),
        .stall_i        (conv_stall),
        .img_addr_o     (conv_img_addr),
        .img_rdata_i    (img_rdata),
        .wgt_addr_o     (conv_wgt_addr),
        .wgt_rdata_i    (wgt_rdata),
        .wgt_busy_o     (conv_wgt_busy),
        .actb_we_o      (conv_actb_we),
        .actb_addr_o    (conv_actb_addr),
        .actb_wdata_o   (conv_actb_wdata),
        .actb_rdata_i   (act_b_rdata),
        .acta_we_o      (conv_acta_we),
        .acta_addr_o    (conv_acta_addr),
        .acta_wdata_o   (conv_acta_wdata),
        .rq_valid_o     (conv_rq_valid),
        .rq_data_o      (conv_rq_data)
    );

    acc_fc u_fc (
        .clk_i       (clk_i),
        .rst_ni      (rst_ni),
        .start_i     (fc_start),
        .done_o      (fc_done),
        .cfg_bias_i  (fc_bias),
        .prefetch_start_i  (conv_start && is_conv1),
        .prefetch_enable_i (fc_prefetch_enable),
        .weights_ready_o   (fc_weights_ready),
        .src_addr_o  (fc_src_addr),
        .src_rdata_i (act_b_rdata),
        .wgt_addr_o  (fc_wgt_addr),
        .wgt_rdata_i (wgt_rdata),
        .res_we_o    (fc_res_we),
        .res_addr_o  (fc_res_addr),
        .res_wdata_o (fc_res_wdata)
    );


    // ----- Memory Port Routing -----
    assign fc_prefetch_enable = !conv_wgt_busy &&
                               !fc_weights_ready &&
                               (is_conv1 || is_conv2 || layer == L_FC);
    always_comb begin
        // External memories
        xmem.img_addr = is_conv1 ? conv_img_addr : '0;
        // Convolution owns WGT through its final return. FC then prefetches
        // during convolution, without reading or changing activation RAM.
        xmem.wgt_addr = conv_wgt_busy ? conv_wgt_addr : fc_wgt_addr;

        // ACT_A: a2 writes from conv2 only
        act_a_we    = conv_acta_we;
        act_a_addr  = conv_acta_addr;
        act_a_wdata = conv_acta_wdata;

        // ACT_B: the conv engine (p1 writes, p1 reads, p2 copy), then fc reads
        act_b_we    = 1'b0;
        act_b_addr  = conv_actb_addr;
        act_b_wdata = conv_actb_wdata;

        // RES: written by fc during L_FC, by the controller otherwise
        res_we    = ctl_res_we;
        res_addr  = ctl_res_addr;
        res_wdata = ctl_res_wdata;

        unique case (layer)
            L_CONV1, L_CONV2: begin
                act_b_we = conv_actb_we;
            end
            L_FC: begin
                act_b_addr = fc_src_addr;
                res_we     = fc_res_we;
                res_addr   = fc_res_addr;
                res_wdata  = fc_res_wdata;
            end
            default: ;
        endcase
    end

    always_comb begin
        unique case (layer)
            L_CONV1, L_CONV2: engine_done = conv_done;
            L_FC:             engine_done = fc_done;
            default:          engine_done = 1'b0;
        endcase
    end


    // ----- Debug Read Port (one cycle latency, like the RAM ports) -----
    mem_sel_e   dbg_sel_q;
    logic [1:0] dbg_lane_q;

    always_ff @(posedge clk_i) begin
        dbg_sel_q  <= dbg.sel;
        dbg_lane_q <= dbg_lane;
    end

    always_comb begin
        unique case (dbg_sel_q)
            MEM_ACT_A: dbg.rdata = {24'd0, act_a_dbg[8*dbg_lane_q +: 8]};
            MEM_ACT_B: dbg.rdata = {24'd0, act_b_dbg[8*dbg_lane_q +: 8]};
            MEM_RES:   dbg.rdata = res_dbg;
            default:   dbg.rdata = '0;
        endcase
    end

    // verilator lint_off UNUSEDSIGNAL
    logic unused;
    assign unused = ^{res_rdata, dbg.addr, act_a_rdata_unused, conv_rq_valid,
                      conv_rq_data[0], conv_rq_data[1], conv_rq_data[2]};
    // verilator lint_on UNUSEDSIGNAL

endmodule
