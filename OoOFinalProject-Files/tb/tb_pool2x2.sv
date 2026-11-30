// tb_pool2x2.sv -- standalone check of the fused raster-order 2x2 max pool.
//
// For every course vector, streams golden a1 (24x24x3) into a pool with
// OUT_W=24 and golden a2 (8x8x3) into a pool with OUT_W=8, one conv output
// pixel per accepted cycle with random idle gaps, and checks every pooled
// word against golden p1 / p2 in address order.
//
//   +vectors=<dir>   course tb/vectors directory (required)
//   +seed=N          gap pattern seed (default 1)

module tb_pool2x2;
    import accelerator_cnn_pkg::*;

    logic clk = 0;
    logic rst_n;
    always #5 clk = ~clk;

    logic start;
    logic v1, v2;
    act_t d1 [3], d2 [3];
    logic        pv1, pv2;
    logic [7:0]  pw1;
    logic [3:0]  pw2;
    logic [23:0] pd1, pd2;

    acc_pool2x2 #(.OUT_W(A1_W), .OUT_H(A1_H)) u_p1 (
        .clk_i(clk), .rst_ni(rst_n), .start_i(start),
        .valid_i(v1), .d_i(d1),
        .pool_valid_o(pv1), .pool_word_o(pw1), .pool_data_o(pd1));

    acc_pool2x2 #(.OUT_W(A2_W), .OUT_H(A2_H)) u_p2 (
        .clk_i(clk), .rst_ni(rst_n), .start_i(start),
        .valid_i(v2), .d_i(d2),
        .pool_valid_o(pv2), .pool_word_o(pw2), .pool_data_o(pd2));

    logic [7:0] gold_a1 [A1_ELEMS];
    logic [7:0] gold_p1 [P1_ELEMS];
    logic [7:0] gold_a2 [A2_ELEMS];
    logic [7:0] gold_p2 [P2_ELEMS];

    int errors = 0, words1 = 0, words2 = 0, checked = 0;
    int unsigned seed;

    // Check pooled words in order as they appear.
    always @(posedge clk) begin
        if (rst_n && pv1) begin
            for (int c = 0; c < 3; c++) begin
                if (int'(pw1) != words1 || pd1[8*c +: 8] !== gold_p1[words1*3 + c]) begin
                    if (errors < 8)
                        $display("  p1 mismatch word=%0d (expected word %0d) lane %0d got %0d expected %0d",
                                 pw1, words1, c, pd1[8*c +: 8], gold_p1[words1*3 + c]);
                    errors++;
                end
            end
            words1++;
        end
        if (rst_n && pv2) begin
            for (int c = 0; c < 3; c++) begin
                if (int'(pw2) != words2 || pd2[8*c +: 8] !== gold_p2[words2*3 + c]) begin
                    if (errors < 8)
                        $display("  p2 mismatch word=%0d (expected word %0d) lane %0d got %0d expected %0d",
                                 pw2, words2, c, pd2[8*c +: 8], gold_p2[words2*3 + c]);
                    errors++;
                end
            end
            words2++;
        end
    end

    task automatic run_vector(input string dir);
        int i1, i2;
        begin
            $readmemh({dir, "/golden_a1.hex"}, gold_a1);
            $readmemh({dir, "/golden_p1.hex"}, gold_p1);
            $readmemh({dir, "/golden_a2.hex"}, gold_a2);
            $readmemh({dir, "/golden_p2.hex"}, gold_p2);
            words1 = 0; words2 = 0;
            @(negedge clk); start = 1;
            @(negedge clk); start = 0;
            i1 = 0; i2 = 0;
            while (i1 < A1_H*A1_W || i2 < A2_H*A2_W) begin
                v1 = (i1 < A1_H*A1_W) && ($urandom(seed) % 4 != 0);
                v2 = (i2 < A2_H*A2_W) && ($urandom(seed) % 3 != 0);
                seed = seed + 7;
                for (int c = 0; c < 3; c++) begin
                    d1[c] = v1 ? gold_a1[i1*3 + c] : 8'hxx;
                    d2[c] = v2 ? gold_a2[i2*3 + c] : 8'hxx;
                end
                if (v1) i1++;
                if (v2) i2++;
                @(negedge clk);
            end
            v1 = 0; v2 = 0;
            repeat (3) @(negedge clk);
            if (words1 != P1_H*P1_W || words2 != P2_H*P2_W) begin
                $display("  %s: pooled word counts %0d/%0d, expected %0d/%0d",
                         dir, words1, words2, P1_H*P1_W, P2_H*P2_W);
                errors++;
            end
            checked++;
        end
    endtask

    initial begin
        string vec_root;
        if (!$value$plusargs("vectors=%s", vec_root)) begin
            $display("tb_pool2x2: pass +vectors=<course tb/vectors dir>");
            $fatal(1);
        end
        if (!$value$plusargs("seed=%d", seed)) seed = 1;
        v1 = 0; v2 = 0; start = 0;
        for (int c = 0; c < 3; c++) begin d1[c] = '0; d2[c] = '0; end
        rst_n = 0;
        repeat (3) @(negedge clk);
        rst_n = 1;

        run_vector({vec_root, "/v0_box"});
        run_vector({vec_root, "/v1_ramp"});
        run_vector({vec_root, "/v2_random"});
        run_vector({vec_root, "/v3_zeros"});
        run_vector({vec_root, "/v4_ones"});
        run_vector({vec_root, "/v5_offset"});

        if (errors == 0)
            $display("TB_POOL2X2 PASS: %0d vectors, p1 and p2 match golden", checked);
        else
            $fatal(1, "TB_POOL2X2 FAIL (%0d errors)", errors);
        $finish;
    end
endmodule
