module rob_640
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    // 10-wide dispatch allocation from Rename
    input  logic [DECODE_WIDTH-1:0] disp_valid_i,
    input  decoded_uop_t            disp_uop_i     [DECODE_WIDTH],
    input  logic [PHYS_REG_BITS-1:0]disp_prd_i     [DECODE_WIDTH],
    input  logic [PHYS_REG_BITS-1:0]disp_old_prd_i [DECODE_WIDTH],
    output logic [ROB_IDX_BITS-1:0] disp_rob_idx_o [DECODE_WIDTH],
    output logic                    rob_full_o,

    // 21-pipe parallel execution writeback completion
    input  logic [20:0]             wb_valid_i,
    input  logic [ROB_IDX_BITS-1:0] wb_rob_idx_i,
    input  logic [20:0]             wb_mispred_i,
    input  logic [XLEN-1:0]         wb_target_i,

    // 10-wide in-order retirement & branch recovery outputs
    output logic [DECODE_WIDTH-1:0] commit_valid_o,
    output logic [PHYS_REG_BITS-1:0]commit_old_prd_o[DECODE_WIDTH],
    output logic                    flush_o,
    output logic [XLEN-1:0]         recover_pc_o
);

    typedef struct packed {
        logic                    valid;
        logic                    done;
        logic                    mispredicted;
        logic [XLEN-1:0]         pc;
        logic [XLEN-1:0]         redirect_pc;
        logic [PHYS_REG_BITS-1:0]prd;
        logic [PHYS_REG_BITS-1:0]old_prd;
    } rob_entry_t;

    rob_entry_t rob [ROB_ENTRIES];
    logic [ROB_IDX_BITS-1:0] head, tail;
    logic [ROB_IDX_BITS:0]   count;

    assign rob_full_o = (count > (ROB_IDX_BITS+1)'(ROB_ENTRIES - DECODE_WIDTH));

    always_comb begin
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            disp_rob_idx_o[i] = (tail + ROB_IDX_BITS'(i)) % ROB_IDX_BITS'(ROB_ENTRIES);
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            head  <= '0;
            tail  <= '0;
            count <= '0;
            flush_o <= 1'b0;
            recover_pc_o <= '0;
            commit_valid_o <= '0;
            for (int r = 0; r < ROB_ENTRIES; r++) rob[r] <= '0;
        end else if (flush_o) begin
            head  <= '0;
            tail  <= '0;
            count <= '0;
            flush_o <= 1'b0;
            commit_valid_o <= '0;
            for (int r = 0; r < ROB_ENTRIES; r++) rob[r] <= '0;
        end else begin
            logic [3:0] enq_cnt, ret_cnt;
            logic [ROB_IDX_BITS-1:0] next_head, next_tail;
            logic stop_retire;

            enq_cnt = 4'd0;
            ret_cnt = 4'd0;
            next_head = head;
            next_tail = tail;
            stop_retire = 1'b0;
            flush_o <= 1'b0;

            // 1. Mark completed instructions across all 21 execution pipes
            for (int p = 0; p < 21; p++) begin
                if (wb_valid_i[p]) begin
                    rob[wb_rob_idx_i[p]].done         <= 1'b1;
                    rob[wb_rob_idx_i[p]].mispredicted <= wb_mispred_i[p];
                    rob[wb_rob_idx_i[p]].redirect_pc  <= wb_target_i[p];
                end
            end

            // 2. Dispatch up to 10 new renamed uops at ROB tail
            if (!rob_full_o) begin
                for (int i = 0; i < DECODE_WIDTH; i++) begin
                    if (disp_valid_i[i]) begin
                        rob[next_tail].valid        <= 1'b1;
                        rob[next_tail].done         <= 1'b0;
                        rob[next_tail].mispredicted <= 1'b0;
                        rob[next_tail].pc           <= disp_uop_i[i].pc;
                        rob[next_tail].prd          <= disp_prd_i[i];
                        rob[next_tail].old_prd      <= disp_old_prd_i[i];
                        next_tail = (next_tail + ROB_IDX_BITS'(1)) % ROB_IDX_BITS'(ROB_ENTRIES);
                        enq_cnt = enq_cnt + 4'd1;
                    end
                end
            end

            // 3. Retire up to 10 completed uops in-order from ROB head
            for (int c = 0; c < DECODE_WIDTH; c++) begin
                commit_valid_o[c]   <= 1'b0;
                commit_old_prd_o[c] <= '0;

                if (!stop_retire && rob[next_head].valid && rob[next_head].done) begin
                    commit_valid_o[c]   <= 1'b1;
                    commit_old_prd_o[c] <= rob[next_head].old_prd;
                    rob[next_head].valid <= 1'b0;

                    if (rob[next_head].mispredicted) begin
                        flush_o      <= 1'b1;
                        recover_pc_o <= rob[next_head].redirect_pc;
                        stop_retire  = 1'b1;
                    end
                    next_head = (next_head + ROB_IDX_BITS'(1)) % ROB_IDX_BITS'(ROB_ENTRIES);
                    ret_cnt = ret_cnt + 4'd1;
                end else begin
                    stop_retire = 1'b1;
                end
            end

            head  <= next_head;
            tail  <= next_tail;
            count <= count + (ROB_IDX_BITS+1)'(enq_cnt) - (ROB_IDX_BITS+1)'(ret_cnt);
        end
    end

endmodule : rob_640
