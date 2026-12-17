module riscv_mclass_top
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    // 10-wide L1 I-Cache fetch interface
    input  logic [DECODE_WIDTH-1:0] fetch_valid_i,
    input  logic [XLEN-1:0]         fetch_pc_i      [DECODE_WIDTH],
    input  logic [31:0]             fetch_inst_i    [DECODE_WIDTH],

    output logic                    core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o,
    output logic                    branch_flush_o,
    output logic [XLEN-1:0]         recover_pc_o
);

    logic                    pred_taken;
    logic [XLEN-1:0]         pred_target;
    logic [2:0]              pred_table;

    decoded_uop_t            dec_uops       [DECODE_WIDTH];
    logic [DECODE_WIDTH-1:0] ren_valid;
    decoded_uop_t            ren_uops       [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0]ren_prs1       [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0]ren_prs2       [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0]ren_prd        [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0]ren_old_prd    [DECODE_WIDTH];
    logic                    fl_empty;

    logic [ROB_IDX_BITS-1:0] disp_rob_idx   [DECODE_WIDTH];
    logic                    rob_full;
    logic [PHYS_REG_BITS-1:0]commit_old_prd [DECODE_WIDTH];

    logic [20:0]             issue_valid;
    decoded_uop_t            issue_uops;
    logic [ROB_IDX_BITS-1:0] issue_rob_idx;
    logic [XLEN-1:0]         op_a;
    logic [XLEN-1:0]         op_b;
    logic [VLEN-1:0]         vec_a;
    logic [VLEN-1:0]         vec_b;

    logic [20:0]             wb_valid;
    logic [ROB_IDX_BITS-1:0] wb_rob_idx;
    logic [XLEN-1:0]         wb_scalar;
    logic [VLEN-1:0]         wb_vec;
    logic [20:0]             wb_mispred;
    logic [XLEN-1:0]         wb_target;

    logic [DECODE_WIDTH-1:0] pred_tk_bus;
    logic [XLEN-1:0]         pred_tg_bus    [DECODE_WIDTH];

    assign core_stall_o = fl_empty || rob_full;

    always_comb begin
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            pred_tk_bus[i] = (i == 0) ? pred_taken  : 1'b0;
            pred_tg_bus[i] = (i == 0) ? pred_target : (fetch_pc_i[i] + 64'd4);
        end
        issue_valid = '0;
        for (int p = 0; p < 21; p++) begin
            issue_uops[p]    = '0;
            issue_rob_idx[p] = '0;
            op_a[p]          = 64'd0;
            op_b[p]          = 64'd0;
            if (p < DECODE_WIDTH && ren_valid[p]) begin
                issue_valid[p]   = 1'b1;
                issue_uops[p]    = ren_uops[p];
                issue_rob_idx[p] = disp_rob_idx[p];
                op_a[p]          = {55'd0, ren_prs1[p]};
                op_b[p]          = {55'd0, ren_prs2[p]};
            end
        end
        for (int v = 0; v < 4; v++) begin
            vec_a[v] = '0;
            vec_b[v] = '0;
        end
    end

    tage_predictor u_tage (
        .clk                (clk),
        .rst_n              (rst_n),
        .req_valid          (fetch_valid_i[0] && !core_stall_o),
        .req_pc             (fetch_pc_i[0]),
        .pred_taken         (pred_taken),
        .pred_target        (pred_target),
        .pred_provider_table(pred_table),
        .upd_valid          (wb_valid[8]),
        .upd_pc             (issue_uops[8].pc),
        .upd_taken          (wb_mispred[8] ^ issue_uops[8].pred_taken),
        .upd_target         (wb_target[8]),
        .upd_mispredicted   (branch_flush_o),
        .upd_provider_table (3'd0),
        .upd_recover_ghist  ('0)
    );

    decode_10wide u_decode (
        .clk            (clk),
        .rst_n          (rst_n),
        .flush_i        (branch_flush_o),
        .stall_i        (core_stall_o),
        .fetch_valid_i  (fetch_valid_i),
        .fetch_pc_i     (fetch_pc_i),
        .fetch_inst_i   (fetch_inst_i),
        .fetch_pred_tk_i(pred_tk_bus),
        .fetch_pred_tg_i(pred_tg_bus),
        .uops_o         (dec_uops)
    );

    rename_10wide u_rename (
        .clk              (clk),
        .rst_n            (rst_n),
        .flush_i          (branch_flush_o),
        .stall_i          (rob_full),
        .uops_i           (dec_uops),
        .commit_valid_i   (commit_valid_o),
        .commit_old_prd_i (commit_old_prd),
        .ren_valid_o      (ren_valid),
        .ren_uop_o        (ren_uops),
        .ren_prs1_o       (ren_prs1),
        .ren_prs2_o       (ren_prs2),
        .ren_prd_o        (ren_prd),
        .ren_old_prd_o    (ren_old_prd),
        .free_list_empty_o(fl_empty)
    );

    rob_640 u_rob (
        .clk             (clk),
        .rst_n           (rst_n),
        .disp_valid_i    (ren_valid),
        .disp_uop_i      (ren_uops),
        .disp_prd_i      (ren_prd),
        .disp_old_prd_i  (ren_old_prd),
        .disp_rob_idx_o  (disp_rob_idx),
        .rob_full_o      (rob_full),
        .wb_valid_i      (wb_valid),
        .wb_rob_idx_i    (wb_rob_idx),
        .wb_mispred_i    (wb_mispred),
        .wb_target_i     (wb_target),
        .commit_valid_o  (commit_valid_o),
        .commit_old_prd_o(commit_old_prd),
        .flush_o         (branch_flush_o),
        .recover_pc_o    (recover_pc_o)
    );

    exec_21pipe_engine u_exec (
        .clk             (clk),
        .rst_n           (rst_n),
        .issue_valid_i   (issue_valid),
        .issue_uop_i     (issue_uops),
        .issue_rob_idx_i (issue_rob_idx),
        .op_a_i          (op_a),
        .op_b_i          (op_b),
        .vec_a_i         (vec_a),
        .vec_b_i         (vec_b),
        .wb_valid_o      (wb_valid),
        .wb_rob_idx_o    (wb_rob_idx),
        .wb_scalar_data_o(wb_scalar),
        .wb_vec_data_o   (wb_vec),
        .wb_mispred_o    (wb_mispred),
        .wb_target_o     (wb_target)
    );

endmodule : riscv_mclass_top
