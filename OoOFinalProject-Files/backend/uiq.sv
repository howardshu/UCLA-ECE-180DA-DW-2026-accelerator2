module uiq
    import rv32_ooo_pkg::*;
    import uiq_pkg::*;
#(
    parameter int unsigned ISSUE_QUEUE_SIZE = 16,
    // Set to 1 if memory operations (loads and stores) must wait for the ROB head before issuing (prevents deadlock)
    parameter bit MEM_HEAD_ONLY = 1'b1
) (
    input  logic              clk_i,
    input  logic              rst_ni,

    // Dispatch
    input  lane_count_t dispatch_count_i,
    input  renamed_bundle_t dispatch_bundle_i,
    output lane_count_t dispatch_accept_count_o,

    // PRF read data for the two dispatching lanes
    input  logic [XLEN-1:0]   prf_src1_val_0_i,
    input  logic              prf_src1_rdy_0_i,
    input  logic [XLEN-1:0]   prf_src2_val_0_i,
    input  logic              prf_src2_rdy_0_i,
    input  logic [XLEN-1:0]   prf_src1_val_1_i,
    input  logic              prf_src1_rdy_1_i,
    input  logic [XLEN-1:0]   prf_src2_val_1_i,
    input  logic              prf_src2_rdy_1_i,

    // Inputs from completion buses (wakeup + value bypass)
    input  logic              completion_valid_0_i,
    input  execution_result_t completion_0_i,
    input  logic              completion_valid_1_i,
    input  execution_result_t completion_1_i,

    // Inputs for branch resolution from frontend interface
    input  logic              branch_resolve_valid_i,
    input  logic              branch_mispredict_i,
    input  rob_tag_t          branch_result_tag_i,

    // ROB head from frontend interface
    input  rob_tag_t          rob_head_tag_i,

    // Functional unit handshakes
    input  logic              issue_alu0_ready_i,
    input  logic              issue_alu1_ready_i,
    input  logic              issue_alu2_ready_i,
    input  logic              issue_mem_ready_i,
    input  logic              issue_branch_ready_i,
    input  logic              issue_csr_ready_i,

    output logic              issue_alu0_valid_o,
    output uiq_issue_t        issue_alu0_o,
    output logic              issue_alu1_valid_o,
    output uiq_issue_t        issue_alu1_o,
    output logic              issue_alu2_valid_o,
    output uiq_issue_t        issue_alu2_o,
    output logic              issue_mem_valid_o,
    output uiq_issue_t        issue_mem_o,
    output logic              issue_branch_valid_o,
    output uiq_issue_t        issue_branch_o,
    output logic              issue_csr_valid_o,
    output uiq_issue_t        issue_csr_o,

    // Ready-table dispatch write ports — driven from what the IQ actually accepted
    output logic              rt_dispatch_we_0_o,
    output logic              rt_dispatch_has_dest_0_o,
    output phys_reg_t         rt_dispatch_pdst_0_o,

    output logic              rt_dispatch_we_1_o,
    output logic              rt_dispatch_has_dest_1_o,
    output phys_reg_t         rt_dispatch_pdst_1_o
);

    // -------------------------------------------------------------------------
    // Local types and declarations
    localparam int unsigned IDX_W   = $clog2(ISSUE_QUEUE_SIZE);
    localparam int unsigned COUNT_W = IDX_W + 1;

    typedef logic [COUNT_W-1:0]          uiq_count_t;
    typedef logic [ISSUE_QUEUE_SIZE-1:0] uiq_mask_t; //issue queue one-hot encoded mask type

    // State
    uiq_entry_t queue_q [ISSUE_QUEUE_SIZE];
    uiq_entry_t queue_d [ISSUE_QUEUE_SIZE];
    uiq_count_t occupancy_q, occupancy_d;

    // Stage 1: wakeup
    uiq_entry_t queue_woken [ISSUE_QUEUE_SIZE];
    uiq_entry_t new_entry_0, new_entry_1;

    // Stage 2: flush
    uiq_mask_t  flush_mask;

    // Stage 3: select
    uiq_mask_t  is_ready;
    uiq_mask_t  alu_req, mem_req, branch_req, csr_req;
    uiq_mask_t  alu_rem_1, alu_rem_2;
    uiq_mask_t  alu0_winner, alu1_winner, alu2_winner;
    uiq_mask_t  mem_winner, branch_winner, csr_winner;
    uiq_mask_t  issue_mask;

    // Stage 4: collapse + insert
    uiq_mask_t  remove_mask;
    uiq_count_t shift_amt [ISSUE_QUEUE_SIZE];
    uiq_count_t new_tail;
    logic [IDX_W-1:0] tail_idx_0, tail_idx_1;   // slots for the accepted lanes

    // Dispatch acceptance
    uiq_count_t available_space;

    // -------------------------------------------------------------------------
    // Helper functions

    // One-hot mask of the oldest set bit
    function automatic uiq_mask_t pick_oldest(input uiq_mask_t req);
        pick_oldest = '0;
        for (int i = 0; i < ISSUE_QUEUE_SIZE; i++) begin
            if (req[i]) begin
                pick_oldest[i] = 1'b1;
                break;
            end
        end
    endfunction

    // Build a queue entry from a dispatching uop and its PRF read data.
    function automatic uiq_entry_t make_entry(
        input renamed_uop_t     uop,
        input logic [XLEN-1:0]  val1,
        input logic             rdy1,
        input logic [XLEN-1:0]  val2,
        input logic             rdy2
    );
        uiq_entry_t entry;
        entry.valid      = 1'b1;
        entry.uop        = uop;
        entry.src1_ready = !uop.decoded.uses_rs1 || rdy1;
        entry.src1_value = uop.decoded.uses_rs1 ? val1 : '0;
        entry.src2_ready = !uop.decoded.uses_rs2 || rdy2;
        entry.src2_value = uop.decoded.uses_rs2 ? val2 : '0;
        return entry;
    endfunction

    // Capture completion-bus values into not-yet-ready source that matches.
    // Check both queued entries and entries being dispatched
    function automatic uiq_entry_t apply_wakeup(
        input uiq_entry_t       e,
        input logic             completion_valid_0,
        input execution_result_t completion_data_0,
        input logic             completion_valid_1,
        input execution_result_t completion_data_1
    );
        uiq_entry_t r;
        logic s1_hit0, s1_hit1, s2_hit0, s2_hit1;

        r = e;

        s1_hit0 = completion_valid_0 && completion_data_0.writeback_valid && (e.uop.psrc1 == completion_data_0.writeback_pdst);
        s1_hit1 = completion_valid_1 && completion_data_1.writeback_valid && (e.uop.psrc1 == completion_data_1.writeback_pdst);
        s2_hit0 = completion_valid_0 && completion_data_0.writeback_valid && (e.uop.psrc2 == completion_data_0.writeback_pdst);
        s2_hit1 = completion_valid_1 && completion_data_1.writeback_valid && (e.uop.psrc2 == completion_data_1.writeback_pdst);

        if (e.valid && !e.src1_ready) begin
            if (s1_hit0) begin
                r.src1_ready = 1'b1;
                r.src1_value = completion_data_0.value;
            end else if (s1_hit1) begin
                r.src1_ready = 1'b1;
                r.src1_value = completion_data_1.value;
            end
        end

        if (e.valid && !e.src2_ready) begin
            if (s2_hit0) begin
                r.src2_ready = 1'b1;
                r.src2_value = completion_data_0.value;
            end else if (s2_hit1) begin
                r.src2_ready = 1'b1;
                r.src2_value = completion_data_1.value;
            end
        end

        return r;
    endfunction

    // Strip queue internal bits before handing a uop to a unit
    // must be called whenever issuing so that FU knows what to expect according to our internal interface
    function automatic uiq_issue_t format_issue(input uiq_entry_t e);
        uiq_issue_t p;
        p.uop        = e.uop;
        p.src1_value = e.src1_value;
        p.src2_value = e.src2_value;
        return p;
    endfunction

    // -------------------------------------------------------------------------
    // Dispatch acceptance / backpressure
        // Uses the registered occupancy -> slots freed this cycle aren't reusable until next cycle
        // Per the frontend_backend_if contract, nothing is accepted during a resolve
    assign available_space = uiq_count_t'(ISSUE_QUEUE_SIZE) - occupancy_q;

    always_comb begin
        dispatch_accept_count_o = '0;
        if (!branch_resolve_valid_i) begin
            if (available_space >= uiq_count_t'(dispatch_count_i))
                dispatch_accept_count_o = dispatch_count_i;
            else  // available_space < dispatch_count_i <= 2, so 0 or 1
                dispatch_accept_count_o = lane_count_t'(available_space);
        end
    end

    // -------------------------------------------------------------------------
    // Ready-table dispatch write ports
    // Only pulse for lanes that were actually accepted by the IQ this cycle.
    assign rt_dispatch_we_0_o       = (dispatch_accept_count_o >= 2'd1);
    assign rt_dispatch_has_dest_0_o = dispatch_bundle_i.lane0.has_destination;
    assign rt_dispatch_pdst_0_o     = dispatch_bundle_i.lane0.pdst;

    assign rt_dispatch_we_1_o       = (dispatch_accept_count_o == 2'd2);
    assign rt_dispatch_has_dest_1_o = dispatch_bundle_i.lane1.has_destination;
    assign rt_dispatch_pdst_1_o     = dispatch_bundle_i.lane1.pdst;

    // -------------------------------------------------------------------------
    // Stage 1: wakeup queued entries and entries being dispatched
    logic lane1_dep_src1, lane1_dep_src2;

    always_comb begin
        for (int i = 0; i < ISSUE_QUEUE_SIZE; i++) begin
            queue_woken[i] = apply_wakeup(queue_q[i],completion_valid_0_i, completion_0_i,completion_valid_1_i, completion_1_i);
            // if correcly resolved, clear the under_unresolved_branch bit for younger instr.
            if (branch_resolve_valid_i)
                queue_woken[i].uop.under_unresolved_branch = 1'b0;
        end
    end

    always_comb begin
         // incoming bundle dependency: lane1 reading lane0's destination must wait for lane0 to write back
        lane1_dep_src1 = dispatch_bundle_i.lane0.has_destination &&
                         (dispatch_bundle_i.lane1.psrc1 == dispatch_bundle_i.lane0.pdst);
        lane1_dep_src2 = dispatch_bundle_i.lane0.has_destination &&
                         (dispatch_bundle_i.lane1.psrc2 == dispatch_bundle_i.lane0.pdst);

        // must apply wakeup to the incoming lanes to ensure that same cycle completions are visible and don't create infinite holdup
        new_entry_0 = apply_wakeup(
            make_entry(dispatch_bundle_i.lane0,
                       prf_src1_val_0_i, prf_src1_rdy_0_i,
                       prf_src2_val_0_i, prf_src2_rdy_0_i),
            completion_valid_0_i, completion_0_i,
            completion_valid_1_i, completion_1_i);

        new_entry_1 = apply_wakeup(
            make_entry(dispatch_bundle_i.lane1,
                       prf_src1_val_1_i, prf_src1_rdy_1_i && !lane1_dep_src1,
                       prf_src2_val_1_i, prf_src2_rdy_1_i && !lane1_dep_src2),
            completion_valid_0_i, completion_0_i,
            completion_valid_1_i, completion_1_i);
    end

    // -------------------------------------------------------------------------
    // Stage 2: branch misprediction flush
    always_comb begin
        flush_mask = '0;
        if (branch_resolve_valid_i && branch_mispredict_i) begin //valid misprediction
            for (int i = 0; i < ISSUE_QUEUE_SIZE; i++)
                flush_mask[i] = queue_q[i].valid && queue_q[i].uop.under_unresolved_branch; // set entries to be flsuhed
        end
    end

    // -------------------------------------------------------------------------
    // Stage 3a: request masks
    // to be flushed entries never request.  CSR can only issue at head of rob
    always_comb begin
        for (int i = 0; i < ISSUE_QUEUE_SIZE; i++) begin
            uop_class_e cls;
            logic       at_head;

            cls = queue_q[i].uop.decoded.uop_class;
            at_head = (queue_q[i].uop.rob_tag == rob_head_tag_i);

            is_ready[i] = queue_q[i].valid &&
                          queue_q[i].src1_ready &&
                          queue_q[i].src2_ready &&
                          !flush_mask[i]; // valid, ready operands, and not going to be flushed

            alu_req[i]    = is_ready[i] && (cls == UOP_ALU);
            mem_req[i]    = is_ready[i] && ((cls == UOP_LOAD) || (cls == UOP_STORE)) && (!MEM_HEAD_ONLY || at_head);
            branch_req[i] = is_ready[i] && ((cls == UOP_BRANCH) || (cls == UOP_JUMP));
            csr_req[i]    = is_ready[i] && (cls == UOP_CSR) && at_head;
        end
    end

    // -------------------------------------------------------------------------
    // Stage 3b: pick winners via age-dependent priority encoder
    // only considers ready FUs
    always_comb begin
        alu0_winner = issue_alu0_ready_i ? pick_oldest(alu_req) : '0;
        alu_rem_1   = alu_req & ~alu0_winner;

        alu1_winner = issue_alu1_ready_i ? pick_oldest(alu_rem_1) : '0;
        alu_rem_2   = alu_rem_1 & ~alu1_winner;

        alu2_winner = issue_alu2_ready_i ? pick_oldest(alu_rem_2) : '0;

        mem_winner    = issue_mem_ready_i    ? pick_oldest(mem_req)    : '0;
        branch_winner = issue_branch_ready_i ? pick_oldest(branch_req) : '0;
        csr_winner    = issue_csr_ready_i    ? pick_oldest(csr_req)    : '0;
    end

    // -------------------------------------------------------------------------
    // Stage 3c: issue outputs and issue_mask
    // Payload comes from queue_woken so the issued uop carries the cleared under_unresolved_branch bit when its branch resolves
    // Source values are identical to queue_q's becuase issue requires registered ready
    always_comb begin
        issue_alu0_valid_o = |alu0_winner;
        issue_alu1_valid_o = |alu1_winner;
        issue_alu2_valid_o = |alu2_winner;
        issue_mem_valid_o = |mem_winner;
        issue_branch_valid_o = |branch_winner;
        issue_csr_valid_o = |csr_winner;

        issue_alu0_o   = '0;
        issue_alu1_o   = '0;
        issue_alu2_o   = '0;
        issue_mem_o    = '0;
        issue_branch_o = '0;
        issue_csr_o    = '0;

        issue_mask = alu0_winner | alu1_winner | alu2_winner | mem_winner  | branch_winner | csr_winner;

        for (int i = 0; i < ISSUE_QUEUE_SIZE; i++) begin
            if (alu0_winner[i]) issue_alu0_o = format_issue(queue_woken[i]);
            if (alu1_winner[i]) issue_alu1_o = format_issue(queue_woken[i]);
            if (alu2_winner[i]) issue_alu2_o = format_issue(queue_woken[i]);
            if (mem_winner[i]) issue_mem_o = format_issue(queue_woken[i]);
            if (branch_winner[i]) issue_branch_o = format_issue(queue_woken[i]);
            if (csr_winner[i]) issue_csr_o = format_issue(queue_woken[i]);
        end
    end

    // -------------------------------------------------------------------------
    // Stage 4: collapse removed entries, then append accepted dispatches
    // Using a pull-style mux: each destination i scans sources j>=i
    always_comb begin
        remove_mask  = issue_mask | flush_mask;

        shift_amt[0] = uiq_count_t'(remove_mask[0]);
        for (int i = 1; i < ISSUE_QUEUE_SIZE; i++)
            shift_amt[i] = shift_amt[i-1] + uiq_count_t'(remove_mask[i]);
    end

    always_comb begin
        // Default: empty slot
        for (int i = 0; i < ISSUE_QUEUE_SIZE; i++)
            queue_d[i] = '0;

        // Collapse UIQ
        for (int i = 0; i < ISSUE_QUEUE_SIZE; i++) begin
            for (int j = i; j < ISSUE_QUEUE_SIZE; j++) begin
                if (queue_woken[j].valid && !remove_mask[j] &&
                    ((j - int'(shift_amt[j])) == i))
                    queue_d[i] = queue_woken[j];
            end
        end

        // Add accepted dispatches at the new tail
        new_tail    = occupancy_q - shift_amt[ISSUE_QUEUE_SIZE-1];
        occupancy_d = new_tail + uiq_count_t'(dispatch_accept_count_o);

        tail_idx_0 = new_tail[IDX_W-1:0];
        tail_idx_1 = IDX_W'(new_tail + uiq_count_t'(1));

        if (dispatch_accept_count_o >= 2'd1)
            queue_d[tail_idx_0] = new_entry_0;
        if (dispatch_accept_count_o == 2'd2)
            queue_d[tail_idx_1] = new_entry_1;
    end

    // -------------------------------------------------------------------------
    // Sequential state update
    always_ff @(posedge clk_i) begin
        if (!rst_ni) begin
            for (int i = 0; i < ISSUE_QUEUE_SIZE; i++)
                queue_q[i].valid <= 1'b0;
            occupancy_q <= '0;
        end else begin
            for (int i = 0; i < ISSUE_QUEUE_SIZE; i++)
                queue_q[i] <= queue_d[i];
            occupancy_q <= occupancy_d;
        end
    end

    // Checks following the interface assertions style
    initial begin
        assert (ISSUE_QUEUE_SIZE >= 2)
            else $fatal(1, "uiq: ISSUE_QUEUE_SIZE must be >= 2 (two-wide dispatch)");
    end

`ifdef ENABLE_PROTOCOL_ASSERTIONS
    always_ff @(posedge clk_i) if (rst_ni) begin
        // Dispatch contract (mirrors frontend_backend_if)
        assert (dispatch_count_i <= 2);
        assert (dispatch_accept_count_o <= dispatch_count_i);
        assert (!branch_resolve_valid_i || dispatch_accept_count_o == 0);

        // Collapsing-queue invariants: no holes, valid bits match occupancy
        assert (occupancy_q <= uiq_count_t'(ISSUE_QUEUE_SIZE));
        for (int i = 0; i < ISSUE_QUEUE_SIZE; i++)
            assert (queue_q[i].valid == (i < occupancy_q));

        // Each queued entry issues at most once, to at most one unit
        assert ($countones(issue_mask) ==
                $countones({issue_alu0_valid_o, issue_alu1_valid_o, issue_alu2_valid_o,
                            issue_mem_valid_o, issue_branch_valid_o, issue_csr_valid_o}));

        // Age order: adjacent entries are strictly increasing in ROB tag
        for (int i = 0; i < ISSUE_QUEUE_SIZE-1; i++) begin
            if (queue_q[i].valid && queue_q[i+1].valid) begin
                assert (rob_tag_distance(queue_q[i+1].uop.rob_tag, queue_q[i].uop.rob_tag) != 0);
                assert (rob_tag_distance(queue_q[i+1].uop.rob_tag, queue_q[i].uop.rob_tag)
                        < rob_tag_flat_t'(ROB_ENTRY_COUNT));
            end
        end

        // CSR ops only issue at the ROB head
        if (issue_csr_valid_o)
            assert (issue_csr_o.uop.rob_tag == rob_head_tag_i);
    end
`endif

endmodule
