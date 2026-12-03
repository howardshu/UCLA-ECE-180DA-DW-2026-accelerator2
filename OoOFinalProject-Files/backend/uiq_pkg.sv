package uiq_pkg;

    import rv32_ooo_pkg::*;

    // One slot in the UIQ
    typedef struct packed {
        logic             valid;
        renamed_uop_t     uop;
        logic [XLEN-1:0]  src1_value;
        logic             src1_ready;
        logic [XLEN-1:0]  src2_value;
        logic             src2_ready;
    } uiq_entry_t;

    // Definition for what a unit receives so it doesn't have the entire UIQ entry
    typedef struct packed {
        renamed_uop_t     uop;
        logic [XLEN-1:0]  src1_value;
        logic [XLEN-1:0]  src2_value;
    } uiq_issue_t;

endpackage
