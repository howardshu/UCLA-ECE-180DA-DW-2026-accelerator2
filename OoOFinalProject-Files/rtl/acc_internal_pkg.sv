// Types and helpers shared by the accelerator's internal modules only.
// Nothing here is part of the cross-team contract.

package acc_internal_pkg;

    import accelerator_cnn_pkg::*;

    // Which layer currently owns the memory ports. The top level muxes every
    // memory port on this, so exactly one engine is active at a time.
    // The 75-PE design fuses pooling into the convolutions, so the controller
    // runs CONV1 -> CONV2 -> FC; the POOL values are kept for the 3-PE
    // prototype on cdr-scaffold.
    typedef enum logic [2:0] {
        L_NONE  = 3'd0,
        L_CONV1 = 3'd1,
        L_POOL1 = 3'd2,
        L_CONV2 = 3'd3,
        L_POOL2 = 3'd4,
        L_FC    = 3'd5
    } layer_e;

    // New array: 25 kernel-tap multipliers per output channel
    localparam int unsigned NUM_OC   = C1_OC;
    localparam int unsigned NUM_TAPS = C1_K * C1_K;
    localparam int unsigned NUM_MULT = NUM_OC * NUM_TAPS;

    // Three-PE engine (acc_conv.sv), kept for the cdr-scaffold fallback only
    localparam int unsigned NUM_PE = NUM_OC;

    // Engine byte-address width: covers IMG (2048) and ACT_A (2048).
    localparam int unsigned BYTE_ADDR_W = 11;

    // Packed activation memories: one word per pixel, one 8-bit lane per
    // channel, so byte (pix*3 + c) of the HWC tensor is word pix, lane c.
    // Depths cover every byte address the debug port can reach.
    localparam int unsigned ACT_LANES     = C1_OC;                  // 3
    localparam int unsigned ACT_WORD_W    = 8 * ACT_LANES;          // 24
    localparam int unsigned ACT_A_WORDS   = (ACT_A_BYTES + ACT_LANES - 1) / ACT_LANES;  // 683
    localparam int unsigned ACT_B_WORDS   = (ACT_B_BYTES + ACT_LANES - 1) / ACT_LANES;  // 171
    localparam int unsigned ACT_A_WADDR_W = $clog2(ACT_A_WORDS);    // 10
    localparam int unsigned ACT_B_WADDR_W = $clog2(ACT_B_WORDS);    //  8
    typedef logic [ACT_WORD_W-1:0] act_word_t;

    // Byte address -> (word, lane) for the debug port, without a divider:
    // floor(a/3) == (a*683) >> 11 for every a in 0..2047.
    // verilator lint_off UNUSEDSIGNAL
    function automatic logic [9:0] byte_to_word(input logic [10:0] a);
        logic [20:0] prod;
        prod = 21'(a) * 21'd683;
        return prod[20:11];
    endfunction

    function automatic logic [1:0] byte_to_lane(input logic [10:0] a);
        logic [11:0] rem;
        rem = 12'(a) - 12'(byte_to_word(a)) * 12'd3;
        return rem[1:0];
    endfunction
    // verilator lint_on UNUSEDSIGNAL

    // Conv requantization, verified against every golden vector:
    // arithmetic shift, then ReLU and saturate to uint8 in one clamp.
    // The caller starts the accumulator at the bias.
    function automatic act_t requant(input acc_t acc, input logic [4:0] shift);
        acc_t shifted;
        shifted = acc >>> shift;
        if (shifted < 0)        return 8'd0;
        else if (shifted > 255) return 8'd255;
        else                    return shifted[7:0];
    endfunction

endpackage
