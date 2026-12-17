module riscv_soc_tile
    import riscv_mclass_pkg::*;
#(
    parameter logic [7:0] CORE_HART_ID = 8'd0
)(
    input  logic                    clk,
    input  logic                    rst_n,

    // StripperOS Supervisor Virtual Memory Control (satp / sfence.vma)
    input  logic                    sfence_vma_i,
    input  logic [15:0]             asid_i,
    input  logic                    vm_enable_i,

    // Hardware Page-Table Walker (PTW) TLB Refill Port
    input  logic                    ptw_fill_valid_i,
    input  logic [15:0]             ptw_fill_asid_i,
    input  logic [35:0]             ptw_fill_vpn_i,
    input  logic [43:0]             ptw_fill_ppn_i,
    input  logic [7:0]              ptw_fill_perms_i,

    // 10-Wide L1 I-Cache Instruction Fetch Input
    input  logic [DECODE_WIDTH-1:0] fetch_valid_i,
    input  logic [XLEN-1:0]         fetch_pc_i      [DECODE_WIDTH],
    input  logic [31:0]             fetch_inst_i    [DECODE_WIDTH],

    // 512-Bit AXI4 / TileLink Unified LPDDR5X / HBM3e SoC Interconnect
    output logic                    soc_axi_arvalid_o,
    output logic [55:0]             soc_axi_araddr_o,
    output logic [7:0]              soc_axi_arid_o,
    input  logic                    soc_axi_arready_i,

    input  logic                    soc_axi_rvalid_i,
    input  logic [55:0]             soc_axi_raddr_i,
    input  logic [511:0]            soc_axi_rdata_i,

    // Tile Status & Performance Telemetry
    output logic                    core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o,
    output logic [2:0]              mmu_page_fault_o,
    output logic [2:0]              l1d_load_hit_o
);

    // Core Frontend + Backend Signals
    logic                    branch_flush;
    logic [XLEN-1:0]         recover_pc;

    // 3 Load + 2 Store Virtual Memory Requests driven from active fetch/commit stream
    logic [2:0]              ld_req_valid;
    logic [XLEN-1:0]         ld_req_pc;
    logic [XLEN-1:0]         ld_req_vaddr;
    logic [ROB_IDX_BITS-1:0] ld_req_rob;

    logic [2:0]              tlb_hit;
    logic [55:0]             ld_paddr;
    logic [XLEN-1:0]         ld_data;

    logic [1:0]              st_req_valid;
    logic [55:0]             st_req_paddr;
    logic [XLEN-1:0]         st_req_data;

    // L1D <-> Unified L2/L3 Cache Wires
    logic                    l2_req_valid;
    logic                    l2_req_is_pf;
    logic [55:0]             l2_req_paddr;
    logic                    l2_req_ready;
    logic                    l2_resp_valid;
    logic [55:0]             l2_resp_paddr;
    logic [511:0]            l2_resp_line;

    assign soc_axi_arid_o = CORE_HART_ID;

    // Generate 3-port Load & 2-port Store memory traffic from decoded Load/Store lanes
    always_comb begin
        for (int p = 0; p < 3; p++) begin
            ld_req_valid[p] = fetch_valid_i[p] && (fetch_inst_i[p][6:0] == 7'b0000011) && !core_stall_o;
            ld_req_pc[p]    = fetch_pc_i[p];
            ld_req_vaddr[p] = fetch_pc_i[p] + {{52{fetch_inst_i[p][31]}}, fetch_inst_i[p][31:20]};
            ld_req_rob[p]   = ROB_IDX_BITS'(p);
        end
        for (int s = 0; s < 2; s++) begin
            st_req_valid[s] = fetch_valid_i[3 + s] && (fetch_inst_i[3 + s][6:0] == 7'b0100011) && !core_stall_o;
            st_req_paddr[s] = fetch_pc_i[3 + s][55:0];
            st_req_data[s]  = fetch_pc_i[3 + s];
        end
    end

    // 1. 10-Wide Superscalar Out-of-Order M-Class Core
    riscv_mclass_top u_core (
        .clk            (clk),
        .rst_n          (rst_n),
        .fetch_valid_i  (fetch_valid_i),
        .fetch_pc_i     (fetch_pc_i),
        .fetch_inst_i   (fetch_inst_i),
        .core_stall_o   (core_stall_o),
        .commit_valid_o (commit_valid_o),
        .branch_flush_o (branch_flush),
        .recover_pc_o   (recover_pc)
    );

    // 2. 3-Port Sv48 Virtual Memory MMU & 64-Entry DTLB (for StripperOS)
    mmu_sv48_tlb u_mmu (
        .clk             (clk),
        .rst_n           (rst_n),
        .sfence_vma_i    (sfence_vma_i),
        .asid_i          (asid_i),
        .vm_enable_i     (vm_enable_i),
        .req_valid_i     (ld_req_valid),
        .vaddr_i         (ld_req_vaddr),
        .tlb_hit_o       (tlb_hit),
        .paddr_o         (ld_paddr),
        .page_fault_o    (mmu_page_fault_o),
        .ptw_fill_valid_i(ptw_fill_valid_i),
        .ptw_fill_asid_i (ptw_fill_asid_i),
        .ptw_fill_vpn_i  (ptw_fill_vpn_i),
        .ptw_fill_ppn_i  (ptw_fill_ppn_i),
        .ptw_fill_perms_i(ptw_fill_perms_i)
    );

    // 3. Non-Blocking L1D Cache (16 MSHRs + PC-Indexed Hardware Stride Prefetcher)
    l1d_nonblocking_prefetch u_l1d (
        .clk            (clk),
        .rst_n          (rst_n),
        .ld_valid_i     (ld_req_valid & tlb_hit & ~mmu_page_fault_o),
        .ld_pc_i        (ld_req_pc),
        .ld_paddr_i     (ld_paddr),
        .ld_rob_idx_i   (ld_req_rob),
        .ld_hit_o       (l1d_load_hit_o),
        .ld_data_o      (ld_data),
        .st_valid_i     (st_req_valid),
        .st_paddr_i     (st_req_paddr),
        .st_data_i      (st_req_data),
        .l2_req_valid_o (l2_req_valid),
        .l2_req_is_pf_o (l2_req_is_pf),
        .l2_req_paddr_o (l2_req_paddr),
        .l2_req_ready_i (l2_req_ready),
        .l2_resp_valid_i(l2_resp_valid),
        .l2_resp_paddr_i(l2_resp_paddr),
        .l2_resp_line_i (l2_resp_line)
    );

    // 4. Unified Inclusive L2/L3 Cache & 512-Bit LPDDR5X/HBM3e Memory Interface
    unified_l2_l3_mem u_l2_l3 (
        .clk              (clk),
        .rst_n            (rst_n),
        .l2_req_valid_i   (l2_req_valid),
        .l2_req_is_pf_i   (l2_req_is_pf),
        .l2_req_paddr_i   (l2_req_paddr),
        .l2_req_ready_o   (l2_req_ready),
        .l2_resp_valid_o  (l2_resp_valid),
        .l2_resp_paddr_o  (l2_resp_paddr),
        .l2_resp_line_o   (l2_resp_line),
        .mem_axi_arvalid_o(soc_axi_arvalid_o),
        .mem_axi_araddr_o (soc_axi_araddr_o),
        .mem_axi_arready_i(soc_axi_arready_i),
        .mem_axi_rvalid_i (soc_axi_rvalid_i),
        .mem_axi_raddr_i  (soc_axi_raddr_i),
        .mem_axi_rdata_i  (soc_axi_rdata_i)
    );

endmodule : riscv_soc_tile
