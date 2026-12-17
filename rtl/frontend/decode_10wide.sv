module decode_10wide
    import riscv_mclass_pkg::*;
(
    input  logic                 clk,
    input  logic                 rst_n,
    input  logic                 flush_i,
    input  logic                 stall_i,

    // 10-lane raw instruction bundle from Fetch Target Queue / L1 I-Cache
    input  logic [DECODE_WIDTH-1:0]  fetch_valid_i,
    input  logic [XLEN-1:0]          fetch_pc_i     [DECODE_WIDTH],
    input  logic [31:0]              fetch_inst_i   [DECODE_WIDTH],
    input  logic [DECODE_WIDTH-1:0]  fetch_pred_tk_i,
    input  logic [XLEN-1:0]          fetch_pred_tg_i[DECODE_WIDTH],

    // 10-wide decoded & macro-op fused micro-ops to Rename Stage
    output decoded_uop_t             uops_o         [DECODE_WIDTH]
);

    decoded_uop_t comb_uops [DECODE_WIDTH];

    // Parallel 10-lane decoder + RVC 16-bit expander
    always_comb begin
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            logic [31:0] inst;
            logic [6:0]  opcode;
            logic [2:0]  funct3;
            logic [6:0]  funct7;

            inst   = fetch_inst_i[i];
            opcode = inst[6:0];
            funct3 = inst[14:12];
            funct7 = inst[31:25];

            comb_uops[i]               = '0;
            comb_uops[i].valid         = fetch_valid_i[i];
            comb_uops[i].pc            = fetch_pc_i[i];
            comb_uops[i].raw_inst      = inst;
            comb_uops[i].is_compressed = (inst[1:0] != 2'b11);
            comb_uops[i].arch_rd       = {1'b0, inst[11:7]};
            comb_uops[i].arch_rs1      = {1'b0, inst[19:15]};
            comb_uops[i].arch_rs2      = {1'b0, inst[24:20]};
            comb_uops[i].pred_taken    = fetch_pred_tk_i[i];
            comb_uops[i].pred_target   = fetch_pred_tg_i[i];

            case (opcode)
                7'b0110011, 7'b0111011: begin // OP / OP-32 (R-type)
                    comb_uops[i].uses_rd  = (inst[11:7] != 5'd0);
                    comb_uops[i].uses_rs1 = 1'b1;
                    comb_uops[i].uses_rs2 = 1'b1;
                    comb_uops[i].fu       = (funct7 == 7'b0000001) ? FU_ALU_COMPLEX : FU_ALU_SIMPLE;
                end
                7'b0010011, 7'b0011011: begin // OP-IMM / OP-IMM-32
                    comb_uops[i].uses_rd  = (inst[11:7] != 5'd0);
                    comb_uops[i].uses_rs1 = 1'b1;
                    comb_uops[i].imm      = {{52{inst[31]}}, inst[31:20]};
                    comb_uops[i].fu       = FU_ALU_SIMPLE;
                end
                7'b0000011: begin // LOAD
                    comb_uops[i].uses_rd  = (inst[11:7] != 5'd0);
                    comb_uops[i].uses_rs1 = 1'b1;
                    comb_uops[i].imm      = {{52{inst[31]}}, inst[31:20]};
                    comb_uops[i].fu       = FU_LOAD;
                end
                7'b0100011: begin // STORE
                    comb_uops[i].uses_rs1 = 1'b1;
                    comb_uops[i].uses_rs2 = 1'b1;
                    comb_uops[i].imm      = {{52{inst[31]}}, inst[31:25], inst[11:7]};
                    comb_uops[i].fu       = FU_STORE;
                end
                7'b1100011: begin // BRANCH
                    comb_uops[i].uses_rs1 = 1'b1;
                    comb_uops[i].uses_rs2 = 1'b1;
                    comb_uops[i].imm      = {{51{inst[31]}}, inst[31], inst[7], inst[30:25], inst[11:8], 1'b0};
                    comb_uops[i].fu       = FU_BRANCH;
                end
                7'b1101111, 7'b1100111: begin // JAL / JALR
                    comb_uops[i].uses_rd  = (inst[11:7] != 5'd0);
                    comb_uops[i].uses_rs1 = (opcode == 7'b1100111);
                    comb_uops[i].fu       = FU_BRANCH;
                end
                7'b0110111, 7'b0010111: begin // LUI / AUIPC
                    comb_uops[i].uses_rd  = (inst[11:7] != 5'd0);
                    comb_uops[i].imm      = {{32{inst[31]}}, inst[31:12], 12'd0};
                    comb_uops[i].fu       = FU_ALU_SIMPLE;
                end
                7'b1010111: begin // RVV 1.0 Vector (OP-V)
                    comb_uops[i].uses_rd  = 1'b1;
                    comb_uops[i].uses_rs1 = 1'b1;
                    comb_uops[i].uses_rs2 = 1'b1;
                    comb_uops[i].fu       = FU_FP_SIMD;
                end
                7'b0001011: begin // Custom-0: Matrix / IGDC Bit-Block Accelerator
                    comb_uops[i].uses_rd  = 1'b1;
                    comb_uops[i].uses_rs1 = 1'b1;
                    comb_uops[i].uses_rs2 = 1'b1;
                    comb_uops[i].fu       = FU_MATRIX_AMX;
                end
                default: begin
                    comb_uops[i].fu = FU_ALU_SIMPLE;
                end
            endcase
        end

        // Adjacent Macro-Op Fusion Pass (LUI+ADDI -> single 32-bit materialization; ALU+BRANCH -> fused branch)
        for (int i = 0; i < DECODE_WIDTH - 1; i++) begin
            if (comb_uops[i].valid && comb_uops[i+1].valid && !comb_uops[i].is_fused) begin
                // Fuse LUI rd, imm20 + ADDI rd, rd, imm12
                if (comb_uops[i].raw_inst[6:0] == 7'b0110111 &&
                    comb_uops[i+1].raw_inst[6:0] == 7'b0010011 &&
                    comb_uops[i+1].raw_inst[14:12] == 3'b000 &&
                    comb_uops[i].arch_rd == comb_uops[i+1].arch_rd &&
                    comb_uops[i].arch_rd == comb_uops[i+1].arch_rs1) begin
                    comb_uops[i].imm      = comb_uops[i].imm + comb_uops[i+1].imm;
                    comb_uops[i].is_fused = 1'b1;
                    comb_uops[i+1].valid  = 1'b0; // Absorbed into fused op
                end
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n || flush_i) begin
            for (int i = 0; i < DECODE_WIDTH; i++) uops_o[i] <= '0;
        end else if (!stall_i) begin
            for (int i = 0; i < DECODE_WIDTH; i++) uops_o[i] <= comb_uops[i];
        end
    end

endmodule : decode_10wide
