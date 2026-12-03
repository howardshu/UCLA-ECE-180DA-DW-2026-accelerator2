// 75-multiplier convolution engine with fused 2x2 max pooling.
//
//   conv1 (conv2_i = 0): IMG (28x28x1)  -> window -> array -> pool -> p1 words in ACT_B
//   conv2 (conv2_i = 1): ACT_B p1 words -> window -> array -> a2 words in ACT_A
//                                                          -> pool -> 16-word p2 buffer
//                        then the p2 buffer is copied into ACT_B words 0..15
//
// Activation memories hold one 24-bit word per pixel, lane c = channel c, so
// the HWC byte layout is preserved (byte = word*3 + c).
//
// Schedule (every read port has one cycle of latency):
//   Weights: an independent loader reads WGT one byte per cycle in [o][r][s][c]
//         order. A new job (start_i in conv1) loads the 75 conv1 weights into
//         c1_w_q, then immediately prefetches the 225 conv2 weights into w_q.
//         Conv1 streams alongside its weight load and only holds back the
//         pixel that completes the first window (source index 116) until
//         c1_weights_ready_q; conv2 normally finds w_q ready.
//   LOAD  only a fallback wait at the start of conv2 if the prefetch has not
//         finished.
//   RUN   issue one source read per cycle (784 IMG bytes or 144 ACT_B words).
//         Returned pixels stream into acc_window; each complete window goes
//         to acc_conv_array. Conv1 sends one slice per window. Conv2 sends
//         the held 24-bit window's lanes 0, 1, 2 on three consecutive cycles
//         (first/last mark lanes 0 and 2), so after issuing a pixel that
//         completes a window the issuer leaves two idle cycles; the window
//         therefore holds until lane 2 has been used. Array outputs (a1/a2)
//         feed acc_pool2x2; conv2 also writes each a2 pixel to ACT_A.
//         RUN ends when every pooled pixel has been produced.
//   COPY  conv2 only: write the 16 p2 words into ACT_B. p1 is no longer
//         needed, and FC finds p2 where the course testbench expects it.
//   done_o pulses for one cycle at the end.
//
// stall_i (test only) blocks new source reads; data already requested is
// always accepted, so a stall delays results without changing them.

module acc_conv75
    import accelerator_cnn_pkg::*;
    import acc_internal_pkg::*;
(
    input  logic                     clk_i,
    input  logic                     rst_ni,

    input  logic                     start_i,
    output logic                     done_o,

    // Layer configuration, stable for the whole layer
    input  logic                     conv2_i,
    input  logic [IMG_ADDR_W-1:0]    cfg_img_base_i,
    input  logic [4:0]               cfg_shift_i,
    input  acc_t                     cfg_bias_i [C1_OC],

    input  logic                     stall_i,

    // IMG read port (conv1)
    output logic [IMG_ADDR_W-1:0]    img_addr_o,
    input  act_t                     img_rdata_i,

    // WGT read port
    output logic [WGT_ADDR_W-1:0]    wgt_addr_o,
    input  wgt_t                     wgt_rdata_i,
    output logic                     wgt_busy_o,

    // ACT_B port: conv1 writes p1; conv2 reads p1, then copies p2 in
    output logic                     actb_we_o,
    output logic [ACT_B_WADDR_W-1:0] actb_addr_o,
    output act_word_t                actb_wdata_o,
    input  act_word_t                actb_rdata_i,

    // ACT_A write port: conv2 writes a2
    output logic                     acta_we_o,
    output logic [ACT_A_WADDR_W-1:0] acta_addr_o,
    output act_word_t                acta_wdata_o,

    // Requantized array outputs (a1 during conv1, a2 during conv2)
    output logic                     rq_valid_o,
    output act_t                     rq_data_o [C1_OC]
);

    localparam int unsigned K   = C1_K;              // 5
    localparam int unsigned NO  = C1_OC;             // 3 output channels
    localparam int unsigned NC  = C1_OC;             // 3 input channels (conv2)
    localparam int unsigned N_P1 = P1_H * P1_W;      // 144 pooled conv1 pixels
    localparam int unsigned N_P2 = P2_H * P2_W;      //  16 pooled conv2 pixels
    localparam int unsigned N_A2 = A2_H * A2_W;      //  64 a2 pixels

    if (C2_K != C1_K || C2_OC != C1_OC || IMG_C != 1 || ACT_LANES != NC) begin : g_bad_cfg
        $error("acc_conv75: built for 5x5 kernels, 3 channels and 1-channel input");
    end

    typedef enum logic [1:0] {S_IDLE, S_LOAD, S_RUN, S_COPY} state_e;
    state_e state_q;

    logic [9:0] n_in;    // source pixels for this layer
    logic [7:0] n_pool;  // pooled pixels for this layer
    logic [4:0] in_w;    // input width
    logic [1:0] last_c;  // last input channel: 2 for conv2, 0 for conv1
    assign n_in = conv2_i ? 10'(N_P1) : 10'(IMG_PIXELS);
    assign n_pool = conv2_i ? 8'(N_P2)         : 8'(N_P1);
    assign in_w   = conv2_i ? 5'(P1_W)         : 5'(IMG_W);
    assign last_c = conv2_i ? 2'(NC - 1)       : 2'd0;


    // ----- Independent weight loader -----
    // Conv1 computes from its own 75-byte bank while the loader fills
    // the existing 225-byte bank with Conv2 weights
    wgt_t c1_w_q [NO][K][K];
    wgt_t w_q    [NO][K][K][NC];

    logic c1_weights_ready_q, c2_weights_ready_q;
    logic new_job;

    logic       ld_active_q;
    logic       ld_conv2_q;
    logic [8:0] ld_cnt, ld_n_w;
    logic [1:0] ld_o, ld_c;
    logic [2:0] ld_r, ld_s;
    logic       ld_issue;

    // Metadata follows the one-cycle WGT read
    logic       ld_ret_q;
    logic       ld_ret_conv2_q;
    logic       ld_ret_last_q;
    logic [1:0] ld_ret_o, ld_ret_c;
    logic [2:0] ld_ret_r, ld_ret_s;

    // start_i also pulses at the Conv2 boundary. Only Conv1 starts
    // a new job and invalidates the prefetched banks
    assign new_job = start_i && !conv2_i;
    assign ld_n_w = ld_conv2_q ? 9'(C2_W_COUNT) : 9'(C1_W_COUNT);
    assign ld_issue = ld_active_q && (ld_cnt < ld_n_w) && !new_job;
    // Keep ownership through the final returned coefficient.
    assign wgt_busy_o = ld_active_q || ld_ret_q;
    assign wgt_addr_o =
        (ld_conv2_q ? WGT_ADDR_W'(WGT_CONV2_BASE) : WGT_ADDR_W'(WGT_CONV1_BASE))
        + WGT_ADDR_W'(ld_cnt);

    // Coefficient contents need no reset; readiness controls their use
    always_ff @(posedge clk_i) begin
        if (rst_ni && !new_job && ld_ret_q) begin
            if (ld_ret_conv2_q)
                w_q[ld_ret_o][ld_ret_r][ld_ret_s][ld_ret_c]
                    <= wgt_rdata_i;
            else
                c1_w_q[ld_ret_o][ld_ret_r][ld_ret_s]
                    <= wgt_rdata_i;
        end
    end

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            ld_active_q <= 1'b0;
            ld_conv2_q  <= 1'b0;
            ld_cnt      <= '0;
            {ld_o, ld_r, ld_s, ld_c} <= '0;

            ld_ret_q       <= 1'b0;
            ld_ret_conv2_q <= 1'b0;
            ld_ret_last_q  <= 1'b0;
            {ld_ret_o, ld_ret_r, ld_ret_s, ld_ret_c} <= '0;

            c1_weights_ready_q <= 1'b0;
            c2_weights_ready_q <= 1'b0;
        end else if (new_job) begin
            // Every job reloads both banks, including changed weights
            ld_active_q <= 1'b1;
            ld_conv2_q  <= 1'b0;
            ld_cnt      <= '0;
            {ld_o, ld_r, ld_s, ld_c} <= '0;

            ld_ret_q       <= 1'b0;
            ld_ret_conv2_q <= 1'b0;
            ld_ret_last_q  <= 1'b0;
            {ld_ret_o, ld_ret_r, ld_ret_s, ld_ret_c} <= '0;

            c1_weights_ready_q <= 1'b0;
            c2_weights_ready_q <= 1'b0;
        end else begin
            ld_ret_q <= ld_issue;

            if (ld_issue) begin
                ld_cnt         <= ld_cnt + 1'b1;
                ld_ret_conv2_q <= ld_conv2_q;
                ld_ret_last_q  <= (ld_cnt == ld_n_w - 9'd1);
                ld_ret_o       <= ld_o;
                ld_ret_r       <= ld_r;
                ld_ret_s       <= ld_s;
                ld_ret_c       <= ld_c;

                // External order: [output][row][column][input channel]
                // Conv1 has one input channel; Conv2 has three
                if (!ld_conv2_q || ld_c == 2'(NC - 1)) begin
                    ld_c <= '0;
                    if (ld_s == 3'(K - 1)) begin
                        ld_s <= '0;
                        if (ld_r == 3'(K - 1)) begin
                            ld_r <= '0;
                            ld_o <= ld_o + 1'b1;
                        end else begin
                            ld_r <= ld_r + 1'b1;
                        end
                    end else begin
                        ld_s <= ld_s + 1'b1;
                    end
                end else begin
                    ld_c <= ld_c + 1'b1;
                end
            end

            // This edge also writes the final returned coefficient
            if (ld_ret_q && ld_ret_last_q) begin
                if (!ld_ret_conv2_q) begin
                    c1_weights_ready_q <= 1'b1;

                    // Immediately schedule Conv2 prefetch
                    ld_conv2_q <= 1'b1;
                    ld_cnt     <= '0;
                    {ld_o, ld_r, ld_s, ld_c} <= '0;
                end else begin
                    c2_weights_ready_q <= 1'b1;
                    ld_active_q        <= 1'b0;
                end
            end
        end
    end


    // ----- RUN: source reads -----
    logic [9:0] src_cnt;
    logic [4:0] in_x, in_y;
    logic [1:0] bubble_q;
    logic       issue, src_valid_q;

    // First Conv1 window ends at source index 116:
    // row 4 * width 28 + column 4
    localparam int unsigned C1_FIRST_WINDOW_IDX = (K - 1) * IMG_W + (K - 1);
    logic source_weights_ok;

    // Allow Conv1 warm-up before its coefficients are ready, but do
    // not request the pixel that creates the first window until ready
    assign source_weights_ok = conv2_i ? c2_weights_ready_q
                : (c1_weights_ready_q || src_cnt < 10'(C1_FIRST_WINDOW_IDX));

    assign issue = (state_q == S_RUN) &&
                   !start_i &&
                   (src_cnt < n_in) &&
                   !stall_i &&
                   (bubble_q == '0) &&
                   source_weights_ok;
    assign img_addr_o = cfg_img_base_i + IMG_ADDR_W'(src_cnt);


    // ----- Windows: conv1 bytes, conv2 packed words -----
    act_t      win1 [K][K];
    act_word_t win2 [K][K];
    logic      win1_valid, win2_valid;

    acc_window #(.DATA_W(8), .IMG_W(IMG_W), .IMG_H(IMG_H)) u_win1 (
        .clk_i          (clk_i),
        .rst_ni         (rst_ni),
        .start_i        (start_i),
        .pixel_valid_i  (src_valid_q && !conv2_i),
        .pixel_i        (img_rdata_i),
        .window_o       (win1),
        .window_valid_o (win1_valid)
    );

    acc_window #(.DATA_W(ACT_WORD_W), .IMG_W(P1_W), .IMG_H(P1_H)) u_win2 (
        .clk_i          (clk_i),
        .rst_ni         (rst_ni),
        .start_i        (start_i),
        .pixel_valid_i  (src_valid_q && conv2_i),
        .pixel_i        (actb_rdata_i),
        .window_o       (win2),
        .window_valid_o (win2_valid)
    );


    // ----- Conv2 lane slicer -----
    logic       slice_busy_q;
    logic [1:0] slice_lane_q, lane;

    assign lane = win2_valid ? 2'd0 : slice_lane_q;

    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            slice_busy_q <= 1'b0;
            slice_lane_q <= '0;
        end else if (start_i) begin
            slice_busy_q <= 1'b0;
            slice_lane_q <= '0;
        end else if (win2_valid) begin
            slice_busy_q <= 1'b1;
            slice_lane_q <= 2'd1;
        end else if (slice_busy_q) begin
            if (slice_lane_q == 2'(NC - 1)) slice_busy_q <= 1'b0;
            else                            slice_lane_q <= slice_lane_q + 1'b1;
        end
    end


    // ----- Array -----
    act_t arr_win [K][K];
    wgt_t arr_w   [NO][K][K];
    logic arr_valid, arr_first, arr_last;
    act_t arr_res [NO];
    logic arr_res_valid;

    // lane stays 0 throughout conv1 (start_i clears the slicer and u_win2
    // never fires), so conv1 sends one slice that is both first and last.
    assign arr_valid = conv2_i ? (win2_valid || slice_busy_q) : win1_valid;
    assign arr_first = (lane == 2'd0);
    assign arr_last  = (lane == last_c);

    always_comb begin
        for (int r = 0; r < K; r++) begin
            for (int s = 0; s < K; s++) begin
                arr_win[r][s] = conv2_i ? win2[r][s][8*lane +: 8] : win1[r][s];
                for (int o = 0; o < NO; o++) begin
                    arr_w[o][r][s] = conv2_i ? w_q[o][r][s][lane] : c1_w_q[o][r][s];
                end
            end
        end
    end

    acc_conv_array u_array (
        .clk_i           (clk_i),
        .rst_ni          (rst_ni),
        .start_i         (start_i),
        .window_i        (arr_win),
        .weights_i       (arr_w),
        .valid_i         (arr_valid),
        .first_channel_i (arr_first),
        .last_channel_i  (arr_last),
        .bias_i          (cfg_bias_i),
        .shift_i         (cfg_shift_i),
        .result_o        (arr_res),
        .valid_o         (arr_res_valid)
    );

    assign rq_valid_o = arr_res_valid;
    assign rq_data_o  = arr_res;


    // ----- Fused pooling -----
    logic                          pool1_valid, pool2_valid;
    logic [$clog2(N_P1)-1:0]       pool1_word;
    logic [$clog2(N_P2)-1:0]       pool2_word;
    act_word_t                     pool1_data, pool2_data;

    acc_pool2x2 #(.OUT_W(A1_W), .OUT_H(A1_H)) u_pool1 (
        .clk_i        (clk_i),
        .rst_ni       (rst_ni),
        .start_i      (start_i),
        .valid_i      (arr_res_valid && !conv2_i),
        .d_i          (arr_res),
        .pool_valid_o (pool1_valid),
        .pool_word_o  (pool1_word),
        .pool_data_o  (pool1_data)
    );

    acc_pool2x2 #(.OUT_W(A2_W), .OUT_H(A2_H)) u_pool2 (
        .clk_i        (clk_i),
        .rst_ni       (rst_ni),
        .start_i      (start_i),
        .valid_i      (arr_res_valid && conv2_i),
        .d_i          (arr_res),
        .pool_valid_o (pool2_valid),
        .pool_word_o  (pool2_word),
        .pool_data_o  (pool2_data)
    );

    act_word_t p2_q [N_P2];
    always_ff @(posedge clk_i) begin
        if (pool2_valid) p2_q[pool2_word] <= pool2_data;
    end


    // ----- Memory outputs -----
    logic [$clog2(N_A2)-1:0] a2_cnt;    // a2 words written so far (raster order)
    logic [7:0]              pool_cnt;  // pooled pixels so far
    logic [3:0]              copy_idx;

    assign acta_we_o    = arr_res_valid && conv2_i;
    assign acta_addr_o  = ACT_A_WADDR_W'(a2_cnt);
    assign acta_wdata_o = {arr_res[2], arr_res[1], arr_res[0]};

    always_comb begin
        if (state_q == S_COPY) begin
            actb_we_o    = 1'b1;
            actb_addr_o  = ACT_B_WADDR_W'(copy_idx);
            actb_wdata_o = p2_q[copy_idx];
        end else if (conv2_i) begin
            actb_we_o    = 1'b0;
            actb_addr_o  = ACT_B_WADDR_W'(src_cnt);
            actb_wdata_o = '0;
        end else begin
            actb_we_o    = pool1_valid;
            actb_addr_o  = ACT_B_WADDR_W'(pool1_word);
            actb_wdata_o = pool1_data;
        end
    end


    // ----- Control -----
    always_ff @(posedge clk_i or negedge rst_ni) begin
        if (!rst_ni) begin
            state_q     <= S_IDLE;
            done_o      <= 1'b0;
            src_cnt     <= '0;
            in_x        <= '0;
            in_y        <= '0;
            bubble_q    <= '0;
            src_valid_q <= 1'b0;
            a2_cnt      <= '0;
            pool_cnt    <= '0;
            copy_idx    <= '0;
        end else begin
            done_o      <= 1'b0;
            src_valid_q <= issue;

            if (start_i) begin
                // Conv1 starts streaming alongside its weight load.
                // Conv2 uses the prefetched bank, or waits for completion.
                state_q <= (conv2_i && !c2_weights_ready_q) ? S_LOAD : S_RUN;
                src_cnt     <= '0;
                src_valid_q <= 1'b0;
                in_x        <= '0;
                in_y        <= '0;
                bubble_q    <= '0;
                a2_cnt     <= '0;
                pool_cnt    <= '0;
                copy_idx    <= '0;
            end else begin
                // source reads; conv2 leaves two idle cycles after each
                // pixel that completes a window (lanes 1 and 2 of the slice)
                if (bubble_q != '0) bubble_q <= bubble_q - 1'b1;
                if (issue) begin
                    src_cnt <= src_cnt + 1'b1;
                    if (in_x >= 5'(K - 1) && in_y >= 5'(K - 1))
                        bubble_q <= last_c;
                    if (in_x == in_w - 1'b1) begin
                        in_x <= '0;
                        in_y <= in_y + 1'b1;
                    end else begin
                        in_x <= in_x + 1'b1;
                    end
                end

                if (acta_we_o)                  a2_cnt   <= a2_cnt + 1'b1;
                if (pool1_valid || pool2_valid) pool_cnt <= pool_cnt + 1'b1;

                unique case (state_q)
                    S_IDLE: ;
                    S_LOAD: if (c2_weights_ready_q) state_q <= S_RUN;
                        // S_LOAD now only a fallback wait for Conv2 readiness
                    S_RUN:  if (pool_cnt == n_pool) begin
                                if (conv2_i) begin
                                    state_q <= S_COPY;
                                end else begin
                                    state_q <= S_IDLE;
                                    done_o  <= 1'b1;
                                end
                            end
                    S_COPY: begin
                                copy_idx <= copy_idx + 1'b1;
                                if (copy_idx == 4'(N_P2 - 1)) begin
                                    state_q <= S_IDLE;
                                    done_o  <= 1'b1;
                                end
                            end
                    default: state_q <= S_IDLE;
                endcase
            end
        end
    end

endmodule
