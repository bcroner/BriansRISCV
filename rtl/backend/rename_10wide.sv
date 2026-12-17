module rename_10wide
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,
    input  logic                    flush_i,
    input  logic                    stall_i,

    // 10-wide decoded uops from Frontend
    input  decoded_uop_t            uops_i          [DECODE_WIDTH],

    // 10-wide committed free-list reclaim from ROB
    input  logic [DECODE_WIDTH-1:0] commit_valid_i,
    input  logic [PHYS_REG_BITS-1:0]commit_old_prd_i[DECODE_WIDTH],

    // Renamed uops out to Issue Queue & 640-entry ROB
    output logic [DECODE_WIDTH-1:0] ren_valid_o,
    output decoded_uop_t            ren_uop_o       [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0]ren_prs1_o      [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0]ren_prs2_o      [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0]ren_prd_o       [DECODE_WIDTH],
    output logic [PHYS_REG_BITS-1:0]ren_old_prd_o   [DECODE_WIDTH],
    output logic                    free_list_empty_o
);

    // Speculative & Architectural Register Alias Tables (32 architectural -> 384 physical)
    logic [PHYS_REG_BITS-1:0] spec_rat;
    logic [PHYS_REG_BITS-1:0] arch_rat;

    // Circular Free List FIFO for physical registers [32 .. 383]
    localparam int unsigned FREE_DEPTH = PHYS_INT_REGS - 32;
    logic [PHYS_REG_BITS-1:0] free_fifo [FREE_DEPTH];
    logic [8:0]               fl_head, fl_tail, fl_count;

    assign free_list_empty_o = (fl_count < 9'(DECODE_WIDTH));

    // Combinational intra-bundle renaming with RAW/WAW forwarding across all 10 lanes
    logic [PHYS_REG_BITS-1:0] lane_prs1    [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] lane_prs2    [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] lane_prd     [DECODE_WIDTH];
    logic [PHYS_REG_BITS-1:0] lane_old_prd [DECODE_WIDTH];
    logic [3:0]               alloc_cnt;

    always_comb begin
        logic [PHYS_REG_BITS-1:0] temp_rat;
        logic [3:0]               alloc_idx;

        for (int r = 0; r < 32; r++) temp_rat[r] = spec_rat[r];
        alloc_idx = 4'd0;

        for (int i = 0; i < DECODE_WIDTH; i++) begin
            lane_prs1[i]    = temp_rat[uops_i[i].arch_rs1[4:0]];
            lane_prs2[i]    = temp_rat[uops_i[i].arch_rs2[4:0]];
            lane_old_prd[i] = temp_rat[uops_i[i].arch_rd[4:0]];
            lane_prd[i]     = '0;

            if (uops_i[i].valid && uops_i[i].uses_rd && (uops_i[i].arch_rd[4:0] != 5'd0)) begin
                logic [8:0] fifo_pos;
                fifo_pos = (fl_head + 9'(alloc_idx)) % 9'(FREE_DEPTH);
                lane_prd[i] = free_fifo[fifo_pos];
                temp_rat[uops_i[i].arch_rd[4:0]] = lane_prd[i];
                alloc_idx = alloc_idx + 4'd1;
            end
        end
        alloc_cnt = alloc_idx;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int r = 0; r < 32; r++) begin
                spec_rat[r] <= PHYS_REG_BITS'(r);
                arch_rat[r] <= PHYS_REG_BITS'(r);
            end
            for (int f = 0; f < FREE_DEPTH; f++) begin
                free_fifo[f] <= PHYS_REG_BITS'(f + 32);
            end
            fl_head  <= 9'd0;
            fl_tail  <= 9'd0;
            fl_count <= 9'(FREE_DEPTH);
            ren_valid_o <= '0;
        end else if (flush_i) begin
            // Single-cycle rollback to committed architectural state
            for (int r = 0; r < 32; r++) spec_rat[r] <= arch_rat[r];
            ren_valid_o <= '0;
        end else begin
            logic [3:0] freed_cnt;
            logic [8:0] next_tail;
            freed_cnt = 4'd0;
            next_tail = fl_tail;

            // Reclaim old physical destination registers at commit
            for (int c = 0; c < DECODE_WIDTH; c++) begin
                if (commit_valid_i[c] && (commit_old_prd_i[c] >= 9'd32)) begin
                    free_fifo[next_tail] <= commit_old_prd_i[c];
                    next_tail = (next_tail + 9'd1) % 9'(FREE_DEPTH);
                    freed_cnt = freed_cnt + 4'd1;
                end
            end
            fl_tail <= next_tail;

            if (!stall_i && !free_list_empty_o) begin
                for (int i = 0; i < DECODE_WIDTH; i++) begin
                    ren_valid_o[i]   <= uops_i[i].valid;
                    ren_uop_o[i]     <= uops_i[i];
                    ren_prs1_o[i]    <= lane_prs1[i];
                    ren_prs2_o[i]    <= lane_prs2[i];
                    ren_prd_o[i]     <= lane_prd[i];
                    ren_old_prd_o[i] <= lane_old_prd[i];

                    if (uops_i[i].valid && uops_i[i].uses_rd && (uops_i[i].arch_rd[4:0] != 5'd0)) begin
                        spec_rat[uops_i[i].arch_rd[4:0]] <= lane_prd[i];
                    end
                end
                fl_head  <= (fl_head + 9'(alloc_cnt)) % 9'(FREE_DEPTH);
                fl_count <= fl_count - 9'(alloc_cnt) + 9'(freed_cnt);
            end else begin
                ren_valid_o <= '0;
                fl_count    <= fl_count + 9'(freed_cnt);
            end
        end
    end

endmodule : rename_10wide
