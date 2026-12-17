module tage_predictor
    import riscv_mclass_pkg::*;
(
    input  logic                 clk,
    input  logic                 rst_n,

    // Fetch prediction request (1 cycle ahead of I-Cache)
    input  logic                 req_valid,
    input  logic [XLEN-1:0]      req_pc,
    output logic                 pred_taken,
    output logic [XLEN-1:0]      pred_target,
    output logic [2:0]           pred_provider_table,

    // Backend branch resolution & misprediction recovery update
    input  logic                 upd_valid,
    input  logic [XLEN-1:0]      upd_pc,
    input  logic                 upd_taken,
    input  logic [XLEN-1:0]      upd_target,
    input  logic                 upd_mispredicted,
    input  logic [2:0]           upd_provider_table,
    input  logic [GHIST_LEN-1:0] upd_recover_ghist
);

    localparam int unsigned BIMODAL_ENTRIES = 1024;
    localparam int unsigned TAGE_ENTRIES    = 512;
    localparam int unsigned TAG_BITS        = 12;

    // Bimodal base predictor (2-bit saturating counters)
    logic [1:0] bimodal_ctr [BIMODAL_ENTRIES];

    // 4 Tagged TAGE tables with geometric history lengths (8, 24, 64, 160)
    typedef struct packed {
        logic                valid;
        logic [TAG_BITS-1:0] tag;
        logic [2:0]          ctr;    // 3-bit signed confidence (4 = weak taken)
        logic [1:0]          u;      // 2-bit usefulness counter
        logic [XLEN-1:0]     target; // Branch target buffer (BTB) entry
    } tage_entry_t;

    tage_entry_t tage_t1 [TAGE_ENTRIES]; // History = 8
    tage_entry_t tage_t2 [TAGE_ENTRIES]; // History = 24
    tage_entry_t tage_t3 [TAGE_ENTRIES]; // History = 64
    tage_entry_t tage_t4 [TAGE_ENTRIES]; // History = 160

    logic [GHIST_LEN-1:0] ghist;

    // Folded geometric history index & tag hashes
    wire [9:0] bim_idx = req_pc[11:2];
    wire [8:0] idx1 = req_pc[10:2] ^ ghist[8:0];
    wire [8:0] idx2 = req_pc[10:2] ^ ghist[17:9]  ^ ghist[23:15];
    wire [8:0] idx3 = req_pc[10:2] ^ ghist[35:27] ^ ghist[63:55];
    wire [8:0] idx4 = req_pc[10:2] ^ ghist[89:81] ^ ghist[159:151];

    wire [TAG_BITS-1:0] tag1 = req_pc[23:12] ^ {4'd0, ghist[7:0]};
    wire [TAG_BITS-1:0] tag2 = req_pc[23:12] ^ ghist[23:12];
    wire [TAG_BITS-1:0] tag3 = req_pc[23:12] ^ ghist[51:40];
    wire [TAG_BITS-1:0] tag4 = req_pc[23:12] ^ ghist[139:128];

    wire hit1 = tage_t1[idx1].valid && (tage_t1[idx1].tag == tag1);
    wire hit2 = tage_t2[idx2].valid && (tage_t2[idx2].tag == tag2);
    wire hit3 = tage_t3[idx3].valid && (tage_t3[idx3].tag == tag3);
    wire hit4 = tage_t4[idx4].valid && (tage_t4[idx4].tag == tag4);

    // Longest-history matching table wins prediction
    always_comb begin
        if (hit4) begin
            pred_provider_table = 3'd4;
            pred_taken          = tage_t4[idx4].ctr[2];
            pred_target         = tage_t4[idx4].target;
        end else if (hit3) begin
            pred_provider_table = 3'd3;
            pred_taken          = tage_t3[idx3].ctr[2];
            pred_target         = tage_t3[idx3].target;
        end else if (hit2) begin
            pred_provider_table = 3'd2;
            pred_taken          = tage_t2[idx2].ctr[2];
            pred_target         = tage_t2[idx2].target;
        end else if (hit1) begin
            pred_provider_table = 3'd1;
            pred_taken          = tage_t1[idx1].ctr[2];
            pred_target         = tage_t1[idx1].target;
        end else begin
            pred_provider_table = 3'd0;
            pred_taken          = bimodal_ctr[bim_idx][1];
            pred_target         = req_pc + 64'd4;
        end
    end

    // Global history update & misprediction recovery + entry allocation
    wire [9:0] upd_bim_idx = upd_pc[11:2];
    wire [8:0] upd_idx1    = upd_pc[10:2] ^ upd_recover_ghist[8:0];
    wire [TAG_BITS-1:0] upd_tag1 = upd_pc[23:12] ^ {4'd0, upd_recover_ghist[7:0]};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ghist <= '0;
            for (int i = 0; i < BIMODAL_ENTRIES; i++) bimodal_ctr[i] <= 2'b01;
            for (int i = 0; i < TAGE_ENTRIES; i++) begin
                tage_t1[i] <= '0;
                tage_t2[i] <= '0;
                tage_t3[i] <= '0;
                tage_t4[i] <= '0;
            end
        end else begin
            if (upd_valid) begin
                // Update bimodal base counter
                if (upd_taken && bimodal_ctr[upd_bim_idx] != 2'b11)
                    bimodal_ctr[upd_bim_idx] <= bimodal_ctr[upd_bim_idx] + 2'd1;
                else if (!upd_taken && bimodal_ctr[upd_bim_idx] != 2'b00)
                    bimodal_ctr[upd_bim_idx] <= bimodal_ctr[upd_bim_idx] - 2'd1;

                // Allocate new tagged entry on misprediction
                if (upd_mispredicted && upd_provider_table == 3'd0) begin
                    tage_t1[upd_idx1].valid  <= 1'b1;
                    tage_t1[upd_idx1].tag    <= upd_tag1;
                    tage_t1[upd_idx1].ctr    <= upd_taken ? 3'd4 : 3'd3;
                    tage_t1[upd_idx1].u      <= 2'd0;
                    tage_t1[upd_idx1].target <= upd_target;
                end

                if (upd_mispredicted) begin
                    ghist <= {upd_recover_ghist[GHIST_LEN-2:0], upd_taken};
                end
            end else if (req_valid) begin
                ghist <= {ghist[GHIST_LEN-2:0], pred_taken};
            end
        end
    end

endmodule : tage_predictor
