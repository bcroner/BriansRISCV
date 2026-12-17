module unified_l2_l3_mem
    import riscv_mclass_pkg::*;
(
    input  logic         clk,
    input  logic         rst_n,

    // L1D Miss & Prefetch Request Port
    input  logic         l2_req_valid_i,
    input  logic         l2_req_is_pf_i,
    input  logic [55:0]  l2_req_paddr_i,
    output logic         l2_req_ready_o,

    output logic         l2_resp_valid_o,
    output logic [55:0]  l2_resp_paddr_o,
    output logic [511:0] l2_resp_line_o,

    // 512-Bit Unified LPDDR5X / HBM3e System Memory Bus
    output logic         mem_axi_arvalid_o,
    output logic [55:0]  mem_axi_araddr_o,
    input  logic         mem_axi_arready_i,

    input  logic         mem_axi_rvalid_i,
    input  logic [55:0]  mem_axi_raddr_i,
    input  logic [511:0] mem_axi_rdata_i
);

    localparam int unsigned L2_LINES = 512; // 32KB L2/L3 unified behavioral slice (64B lines)

    typedef struct packed {
        logic         valid;
        logic [40:0]  tag;   // paddr[55:15]
        logic [511:0] data;
    } l2_line_t;

    l2_line_t l2_cache [L2_LINES];

    wire [8:0]  req_idx = l2_req_paddr_i[14:6];
    wire [40:0] req_tag = l2_req_paddr_i[55:15];
    wire        l2_hit  = l2_req_valid_i && l2_cache[req_idx].valid && (l2_cache[req_idx].tag == req_tag);

    assign l2_req_ready_o    = l2_hit || mem_axi_arready_i;
    assign mem_axi_arvalid_o = l2_req_valid_i && !l2_hit;
    assign mem_axi_araddr_o  = {l2_req_paddr_i[55:6], 6'd0};

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            l2_resp_valid_o <= 1'b0;
            l2_resp_paddr_o <= '0;
            l2_resp_line_o  <= '0;
            for (int i = 0; i < L2_LINES; i++) l2_cache[i] <= '0;
        end else begin
            l2_resp_valid_o <= 1'b0;

            if (l2_hit) begin
                l2_resp_valid_o <= 1'b1;
                l2_resp_paddr_o <= {l2_req_paddr_i[55:6], 6'd0};
                l2_resp_line_o  <= l2_cache[req_idx].data;
            end else if (mem_axi_rvalid_i) begin
                logic [8:0] fill_idx;
                fill_idx = mem_axi_raddr_i[14:6];
                l2_cache[fill_idx].valid <= 1'b1;
                l2_cache[fill_idx].tag   <= mem_axi_raddr_i[55:15];
                l2_cache[fill_idx].data  <= mem_axi_rdata_i;

                l2_resp_valid_o <= 1'b1;
                l2_resp_paddr_o <= {mem_axi_raddr_i[55:6], 6'd0};
                l2_resp_line_o  <= mem_axi_rdata_i;
            end
        end
    end

endmodule : unified_l2_l3_mem
