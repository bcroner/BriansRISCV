package riscv_mclass_pkg;

    // M-Class Superscalar Core Parameters (Targeting > Apple Silicon IPC)
    localparam int unsigned XLEN             = 64;
    localparam int unsigned VLEN             = 256;  // 256-bit RVV 1.0 Vector Engine
    localparam int unsigned FETCH_WIDTH_BITS = 512;  // 64-byte L1I fetch bundle (up to 16 RVC or 16 RV32)
    localparam int unsigned DECODE_WIDTH     = 10;   // 10-wide superscalar decode & rename
    localparam int unsigned ROB_ENTRIES      = 640;  // 640-entry Reorder Buffer (exceeds M3/M4)
    localparam int unsigned PHYS_INT_REGS    = 384;  // 384 physical 64-bit integer registers
    localparam int unsigned PHYS_FP_REGS     = 384;  // 384 physical FP/Vector registers
    localparam int unsigned PHYS_REG_BITS    = 9;    // clog2(384)
    localparam int unsigned ROB_IDX_BITS     = 10;   // clog2(640)
    localparam int unsigned FTQ_ENTRIES      = 32;   // Decoupled Fetch Target Queue depth
    localparam int unsigned GHIST_LEN        = 160;  // Global branch history register length

    typedef enum logic [3:0] {
        FU_ALU_SIMPLE  = 4'd0, // 1-cycle integer ALU (6 pipes)
        FU_ALU_COMPLEX = 4'd1, // Mul/Div/Bitmanip/Crypto (2 pipes)
        FU_BRANCH      = 4'd2, // Branch resolution unit (2 pipes)
        FU_LOAD        = 4'd3, // L1D Load AGU (3 pipes)
        FU_STORE       = 4'd4, // L1D Store AGU/Data (2 pipes)
        FU_FP_SIMD     = 4'd5, // 256-bit RVV 1.0 & FMA (4 pipes)
        FU_MATRIX_AMX  = 4'd6  // Tile Matrix / IGDC Bit-Accelerator (2 pipes)
    } func_unit_e;

    typedef struct packed {
        logic               valid;
        logic [XLEN-1:0]    pc;
        logic [31:0]        raw_inst;
        logic               is_compressed;
        logic               is_fused;       // Macro-op fused pair (e.g., LUI+ADDI or CMP+Bcc)
        func_unit_e         fu;
        logic [5:0]         arch_rd;
        logic [5:0]         arch_rs1;
        logic [5:0]         arch_rs2;
        logic               uses_rd;
        logic               uses_rs1;
        logic               uses_rs2;
        logic [XLEN-1:0]    imm;
        logic               pred_taken;
        logic [XLEN-1:0]    pred_target;
    } decoded_uop_t;

endpackage : riscv_mclass_pkg
