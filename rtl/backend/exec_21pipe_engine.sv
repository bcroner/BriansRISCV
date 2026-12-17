module exec_21pipe_engine
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    // Issue ports for 21 parallel execution pipes:
    // [0..5]=6x ALU_SIMPLE, [6..7]=2x ALU_COMPLEX, [8..9]=2x BRANCH,
    // [10..12]=3x LOAD, [13..14]=2x STORE, [15..18]=4x RVV_256_SIMD, [19..20]=2x MATRIX/IGDC_ACCEL
    input  logic [20:0]             issue_valid_i,
    input  decoded_uop_t            issue_uop_i,
    input  logic [ROB_IDX_BITS-1:0] issue_rob_idx_i,
    input  logic [XLEN-1:0]         op_a_i,
    input  logic [XLEN-1:0]         op_b_i,
    input  logic [VLEN-1:0]         vec_a_i,
    input  logic [VLEN-1:0]         vec_b_i,

    // 21-pipe Writeback outputs to ROB & Physical Register File
    output logic [20:0]             wb_valid_o,
    output logic [ROB_IDX_BITS-1:0] wb_rob_idx_o,
    output logic [XLEN-1:0]         wb_scalar_data_o[21],
    output logic [VLEN-1:0]         wb_vec_data_o,
    output logic [20:0]             wb_mispred_o,
    output logic [XLEN-1:0]         wb_target_o     [21]
);

    // Hardware IGDC Bit-Block Swap helper (swaps two adjacent 2^k bit blocks inside 64-bit word)
    function automatic logic [63:0] igdc_block_swap64(input logic [63:0] word, input logic [5:0] k);
        logic [63:0] res;
        int unsigned block_sz;
        res = word;
        block_sz = 1 << k[2:0];
        if (block_sz <= 32) begin
            for (int b = 0; b < 32; b++) begin
                if (b < block_sz) begin
                    res[b]            = word[b + block_sz];
                    res[b + block_sz] = word[b];
                end
            end
        end
        return res;
    endfunction

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wb_valid_o   <= '0;
            wb_mispred_o <= '0;
            for (int p = 0; p < 21; p++) begin
                wb_rob_idx_o[p]     <= '0;
                wb_scalar_data_o[p] <= '0;
                wb_target_o[p]      <= '0;
            end
            for (int v = 0; v < 4; v++) wb_vec_data_o[v] <= '0;
        end else begin
            for (int p = 0; p < 21; p++) begin
                wb_valid_o[p]       <= issue_valid_i[p];
                wb_rob_idx_o[p]     <= issue_rob_idx_i[p];
                wb_mispred_o[p]     <= 1'b0;
                wb_target_o[p]      <= issue_uop_i[p].pc + 64'd4;
                wb_scalar_data_o[p] <= '0;

                if (issue_valid_i[p]) begin
                    if (p <= 5) begin
                        // Pipes 0..5: 6x Single-Cycle Integer ALUs
                        case (issue_uop_i[p].raw_inst[14:12])
                            3'b000: wb_scalar_data_o[p] <= op_a_i[p] + op_b_i[p];
                            3'b100: wb_scalar_data_o[p] <= op_a_i[p] ^ op_b_i[p];
                            3'b110: wb_scalar_data_o[p] <= op_a_i[p] | op_b_i[p];
                            3'b111: wb_scalar_data_o[p] <= op_a_i[p] & op_b_i[p];
                            default:wb_scalar_data_o[p] <= op_a_i[p] + issue_uop_i[p].imm;
                        endcase
                    end else if (p <= 7) begin
                        // Pipes 6..7: 2x Complex ALU (64-bit Multiplier)
                        wb_scalar_data_o[p] <= op_a_i[p] * op_b_i[p];
                    end else if (p <= 9) begin
                        // Pipes 8..9: 2x Branch Resolution Units
                        logic taken;
                        logic [XLEN-1:0] actual_tg;
                        taken = (op_a_i[p] == op_b_i[p]);
                        actual_tg = taken ? (issue_uop_i[p].pc + issue_uop_i[p].imm)
                                          : (issue_uop_i[p].pc + 64'd4);
                        wb_target_o[p]  <= actual_tg;
                        wb_mispred_o[p] <= (taken != issue_uop_i[p].pred_taken) ||
                                           (taken && (actual_tg != issue_uop_i[p].pred_target));
                    end else if (p <= 14) begin
                        // Pipes 10..14: 3x Load AGU + 2x Store AGU
                        wb_scalar_data_o[p] <= op_a_i[p] + issue_uop_i[p].imm;
                    end else if (p >= 19) begin
                        // Pipes 19..20: 2x Custom Matrix / IGDC Hardware Bit-Block Swap Engines
                        wb_scalar_data_o[p] <= igdc_block_swap64(op_a_i[p], op_b_i[p][5:0]);
                    end
                end
            end

            // Pipes 15..18: 4x 256-Bit RVV 1.0 Vector SIMD Engines
            for (int v = 0; v < 4; v++) begin
                if (issue_valid_i[15 + v]) begin
                    for (int lane = 0; lane < 4; lane++) begin
                        wb_vec_data_o[v][lane*64 +: 64] <=
                            vec_a_i[v][lane*64 +: 64] + vec_b_i[v][lane*64 +: 64];
                    end
                end
            end
        end
    end

endmodule : exec_21pipe_engine
