module l1d_nonblocking_prefetch
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    // 3 Parallel Load Ports from Load AGUs
    input  logic [2:0]              ld_valid_i,
    input  logic [XLEN-1:0]         ld_pc_i,
    input  logic [55:0]             ld_paddr_i,
    input  logic [ROB_IDX_BITS-1:0] ld_rob_idx_i,
    output logic [2:0]              ld_hit_o,
    output logic [XLEN-1:0]         ld_data_o,

    // 2 Parallel Store Ports from Store Queue
    input  logic [1:0]              st_valid_i,
    input  logic [55:0]             st_paddr_i,
    input  logic [XLEN-1:0]         st_data_i,

    // Unified L2/L3 Cache Refill & Stride Prefetch Interface (512-bit cache lines)
    output logic                    l2_req_valid_o,
    output logic                    l2_req_is_pf_o,
    output logic [55:0]             l2_req_paddr_o,
    input  logic                    l2_req_ready_i,

    input  logic                    l2_resp_valid_i,
    input  logic [55:0]             l2_resp_paddr_i,
    input  logic [511:0]            l2_resp_line_i
);

    localparam int unsigned L1_LINES     = 128; // 8KB fast direct-mapped behavioral slice (64B lines)
    localparam int unsigned MSHR_ENTRIES = 16;  // 16 non-blocking Miss Status Holding Registers
    localparam int unsigned PF_ENTRIES   = 16;  // 16-entry PC-indexed Hardware Stride Prefetcher

    typedef struct packed {
        logic         valid;
        logic [42:0]  tag;   // paddr[55:13]
        logic [511:0] data;  // 64-byte cache line
    } l1_line_t;

    l1_line_t l1_array [L1_LINES];

    // MSHR table for non-blocking out-of-order cache misses
    typedef struct packed {
        logic                    valid;
        logic                    issued;
        logic [55:0]             line_addr;
        logic [ROB_IDX_BITS-1:0] rob_idx;
    } mshr_t;

    mshr_t mshr [MSHR_ENTRIES];

    // Stride Prefetcher Table (PC -> last_addr, stride, confidence)
    typedef struct packed {
        logic        valid;
        logic [15:0] pc_tag;
        logic [55:0] last_addr;
        logic [55:0] stride;
        logic [1:0]  conf;
    } stride_pf_t;

    stride_pf_t pf_table [PF_ENTRIES];
    logic        pf_pending;
    logic [55:0] pf_addr_reg;

    // 3-port L1D parallel read lookup
    always_comb begin
        for (int p = 0; p < 3; p++) begin
            logic [6:0]  idx;
            logic [42:0] tag;
            logic [2:0]  word_off;

            idx      = ld_paddr_i[p][12:6];
            tag      = ld_paddr_i[p][55:13];
            word_off = ld_paddr_i[p][5:3];

            ld_hit_o[p]  = ld_valid_i[p] && l1_array[idx].valid && (l1_array[idx].tag == tag);
            ld_data_o[p] = l1_array[idx].data[word_off*64 +: 64];
        end
    end

    // Arbitrate L2 requests: demand MSHR misses take priority over hardware stride prefetches
    logic [3:0] mshr_issue_idx;
    logic       mshr_has_unissued;

    always_comb begin
        mshr_issue_idx    = 4'd0;
        mshr_has_unissued = 1'b0;
        for (int m = 0; m < MSHR_ENTRIES; m++) begin
            if (mshr[m].valid && !mshr[m].issued && !mshr_has_unissued) begin
                mshr_issue_idx    = 4'(m);
                mshr_has_unissued = 1'b1;
            end
        end

        l2_req_valid_o = mshr_has_unissued || pf_pending;
        l2_req_is_pf_o = !mshr_has_unissued && pf_pending;
        l2_req_paddr_o = mshr_has_unissued ? mshr[mshr_issue_idx].line_addr : pf_addr_reg;
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pf_pending  <= 1'b0;
            pf_addr_reg <= '0;
            for (int i = 0; i < L1_LINES; i++)     l1_array[i] <= '0;
            for (int m = 0; m < MSHR_ENTRIES; m++) mshr[m]     <= '0;
            for (int f = 0; f < PF_ENTRIES; f++)   pf_table[f] <= '0;
        end else begin
            // 1. Handle Store commits into L1D
            for (int s = 0; s < 2; s++) begin
                if (st_valid_i[s]) begin
                    logic [6:0]  s_idx;
                    logic [42:0] s_tag;
                    logic [2:0]  s_off;
                    s_idx = st_paddr_i[s][12:6];
                    s_tag = st_paddr_i[s][55:13];
                    s_off = st_paddr_i[s][5:3];
                    if (l1_array[s_idx].valid && (l1_array[s_idx].tag == s_tag)) begin
                        l1_array[s_idx].data[s_off*64 +: 64] <= st_data_i[s];
                    end
                end
            end

            // 2. Allocate MSHR on L1D Load Miss + train Hardware Stride Prefetcher on Port 0
            if (ld_valid_i[0]) begin
                logic [3:0]  pf_idx;
                logic [55:0] cur_stride;
                pf_idx     = ld_pc_i[0][5:2];
                cur_stride = ld_paddr_i[0] - pf_table[pf_idx].last_addr;

                if (pf_table[pf_idx].valid && (pf_table[pf_idx].pc_tag == ld_pc_i[0][21:6])) begin
                    if (cur_stride == pf_table[pf_idx].stride && cur_stride != 56'd0) begin
                        if (pf_table[pf_idx].conf != 2'b11)
                            pf_table[pf_idx].conf <= pf_table[pf_idx].conf + 2'd1;
                        if (pf_table[pf_idx].conf >= 2'b10 && !pf_pending) begin
                            pf_pending  <= 1'b1;
                            pf_addr_reg <= {ld_paddr_i[0][55:6] + (cur_stride[55:6] << 1), 6'd0};
                        end
                    end else begin
                        pf_table[pf_idx].stride <= cur_stride;
                        pf_table[pf_idx].conf   <= 2'b01;
                    end
                end else begin
                    pf_table[pf_idx].valid     <= 1'b1;
                    pf_table[pf_idx].pc_tag    <= ld_pc_i[0][21:6];
                    pf_table[pf_idx].stride    <= 56'd64;
                    pf_table[pf_idx].conf      <= 2'b01;
                end
                pf_table[pf_idx].last_addr <= ld_paddr_i[0];
            end

            // Allocate MSHR for missed loads
            for (int p = 0; p < 3; p++) begin
                if (ld_valid_i[p] && !ld_hit_o[p]) begin
                    logic allocated;
                    allocated = 1'b0;
                    for (int m = 0; m < MSHR_ENTRIES; m++) begin
                        if (!mshr[m].valid && !allocated) begin
                            mshr[m].valid     <= 1'b1;
                            mshr[m].issued    <= 1'b0;
                            mshr[m].line_addr <= {ld_paddr_i[p][55:6], 6'd0};
                            mshr[m].rob_idx   <= ld_rob_idx_i[p];
                            allocated         = 1'b1;
                        end
                    end
                end
            end

            // 3. Handshake L2 request
            if (l2_req_valid_o && l2_req_ready_i) begin
                if (mshr_has_unissued) mshr[mshr_issue_idx].issued <= 1'b1;
                else                   pf_pending <= 1'b0;
            end

            // 4. Fill L1D line & clear matching MSHRs on L2 response
            if (l2_resp_valid_i) begin
                logic [6:0] r_idx;
                r_idx = l2_resp_paddr_i[12:6];
                l1_array[r_idx].valid <= 1'b1;
                l1_array[r_idx].tag   <= l2_resp_paddr_i[55:13];
                l1_array[r_idx].data  <= l2_resp_line_i;

                for (int m = 0; m < MSHR_ENTRIES; m++) begin
                    if (mshr[m].valid && (mshr[m].line_addr == {l2_resp_paddr_i[55:6], 6'd0})) begin
                        mshr[m].valid <= 1'b0;
                    end
                end
            end
        end
    end

endmodule : l1d_nonblocking_prefetch
