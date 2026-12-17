module mmu_sv48_tlb
    import riscv_mclass_pkg::*;
(
    input  logic              clk,
    input  logic              rst_n,
    input  logic              sfence_vma_i, // TLB flush on StripperOS context switch
    input  logic [15:0]       asid_i,       // Current StripperOS Address Space ID
    input  logic              vm_enable_i,  // satp.MODE == Sv48 (9)

    // 3 parallel virtual-to-physical translation ports (matching 3 Load AGUs)
    input  logic [2:0]        req_valid_i,
    input  logic [XLEN-1:0]   vaddr_i,
    output logic [2:0]        tlb_hit_o,
    output logic [55:0]       paddr_o,
    output logic [2:0]        page_fault_o,

    // Hardware Page-Table Walker (PTW) refill port
    input  logic              ptw_fill_valid_i,
    input  logic [15:0]       ptw_fill_asid_i,
    input  logic [35:0]       ptw_fill_vpn_i,  // 36-bit VPN for 4KB Sv48 pages
    input  logic [43:0]       ptw_fill_ppn_i,  // 44-bit PPN (56-bit physical space)
    input  logic [7:0]        ptw_fill_perms_i // {D, A, G, U, X, W, R, V}
);

    localparam int unsigned TLB_ENTRIES = 64;

    typedef struct packed {
        logic        valid;
        logic [15:0] asid;
        logic [35:0] vpn;
        logic [43:0] ppn;
        logic [7:0]  perms;
    } sv48_tlb_entry_t;

    sv48_tlb_entry_t tlb [TLB_ENTRIES];
    logic [5:0]      repl_ptr;

    // Parallel 3-port CAM lookup across 64-entry Sv48 TLB
    always_comb begin
        for (int p = 0; p < 3; p++) begin
            tlb_hit_o[p]    = 1'b0;
            paddr_o[p]      = vaddr_i[p][55:0];
            page_fault_o[p] = 1'b0;

            if (req_valid_i[p]) begin
                if (!vm_enable_i) begin
                    // Bare physical mode (M-mode / StripperOS kernel boot)
                    tlb_hit_o[p] = 1'b1;
                    paddr_o[p]   = vaddr_i[p][55:0];
                end else begin
                    // Canonical Sv48 sign-extension check on bits [63:47]
                    if (vaddr_i[p][63:48] != {16{vaddr_i[p][47]}}) begin
                        page_fault_o[p] = 1'b1;
                    end else begin
                        for (int e = 0; e < TLB_ENTRIES; e++) begin
                            if (tlb[e].valid &&
                                (tlb[e].asid == asid_i || tlb[e].perms[5]) &&
                                (tlb[e].vpn == vaddr_i[p][47:12])) begin
                                tlb_hit_o[p] = 1'b1;
                                paddr_o[p]   = {tlb[e].ppn, vaddr_i[p][11:0]};
                                if (!tlb[e].perms[0] || !tlb[e].perms[1]) begin
                                    page_fault_o[p] = 1'b1;
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n || sfence_vma_i) begin
            repl_ptr <= 6'd0;
            for (int e = 0; e < TLB_ENTRIES; e++) tlb[e] <= '0;
        end else if (ptw_fill_valid_i) begin
            tlb[repl_ptr].valid <= 1'b1;
            tlb[repl_ptr].asid  <= ptw_fill_asid_i;
            tlb[repl_ptr].vpn   <= ptw_fill_vpn_i;
            tlb[repl_ptr].ppn   <= ptw_fill_ppn_i;
            tlb[repl_ptr].perms <= ptw_fill_perms_i;
            repl_ptr            <= repl_ptr + 6'd1;
        end
    end

endmodule : mmu_sv48_tlb
