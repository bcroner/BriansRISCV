module riscv_quad_cluster
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned NUM_CORES = 4
)(
    input  logic                    clk,
    input  logic                    rst_n,

    // Per-Core StripperOS Supervisor MMU Control
    input  logic [NUM_CORES-1:0]    sfence_vma_i,
    input  logic [15:0]             asid_i          [NUM_CORES],
    input  logic [NUM_CORES-1:0]    vm_enable_i,

    // Per-Core PTW TLB Refill
    input  logic [NUM_CORES-1:0]    ptw_fill_valid_i,
    input  logic [15:0]             ptw_fill_asid_i [NUM_CORES],
    input  logic [35:0]             ptw_fill_vpn_i  [NUM_CORES],
    input  logic [43:0]             ptw_fill_ppn_i  [NUM_CORES],
    input  logic [7:0]              ptw_fill_perms_i[NUM_CORES],

    // Per-Core 10-Wide L1 I-Cache Fetch Bundles
    input  logic [DECODE_WIDTH-1:0] fetch_valid_i   [NUM_CORES],
    input  logic [XLEN-1:0]         fetch_pc_i      [NUM_CORES][DECODE_WIDTH],
    input  logic [31:0]             fetch_inst_i    [NUM_CORES][DECODE_WIDTH],

    // Shared 512-Bit Unified LPDDR5X / HBM3e System Memory Bus
    output logic                    mem_axi_arvalid_o,
    output logic [55:0]             mem_axi_araddr_o,
    output logic [7:0]              mem_axi_arid_o,
    input  logic                    mem_axi_arready_i,

    input  logic                    mem_axi_rvalid_i,
    input  logic [55:0]             mem_axi_raddr_i,
    input  logic [7:0]              mem_axi_rid_i,
    input  logic [511:0]            mem_axi_rdata_i,

    // Cluster Status & Per-Core Commit Telemetry
    output logic [NUM_CORES-1:0]    core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o  [NUM_CORES],
    output logic [2:0]              mmu_page_fault_o[NUM_CORES]
);

    // MOESI Coherency Directory (256 tracked 64-byte lines)
    typedef enum logic [2:0] {
        MOESI_I = 3'd0, // Invalid
        MOESI_S = 3'd1, // Shared
        MOESI_E = 3'd2, // Exclusive
        MOESI_O = 3'd3, // Owned (dirty shared, core-to-core intervention capable)
        MOESI_M = 3'd4  // Modified
    } moesi_state_e;

    typedef struct packed {
        moesi_state_e        state;
        logic [41:0]         tag;
        logic [NUM_CORES-1:0]sharers;
        logic [1:0]          owner;
        logic [511:0]        snoop_data;
    } moesi_dir_entry_t;

    moesi_dir_entry_t dir;

    // Per-tile AXI4 interconnect signals
    logic [NUM_CORES-1:0] tile_arvalid;
    logic [55:0]          tile_araddr  [NUM_CORES];
    logic [7:0]           tile_arid    [NUM_CORES];
    logic [NUM_CORES-1:0] tile_arready;

    logic [NUM_CORES-1:0] tile_rvalid;
    logic [55:0]          tile_raddr   [NUM_CORES];
    logic [511:0]         tile_rdata   [NUM_CORES];
    logic [2:0]           tile_l1_hit  [NUM_CORES];

    // Instantiate 4 Coherent M-Class RISC-V SoC Tiles (40-wide aggregate decode/rename!)
    genvar c;
    generate
        for (c = 0; c < NUM_CORES; c++) begin : gen_smp_tile
            riscv_soc_tile #(
                .CORE_HART_ID(8'(c))
            ) u_tile (
                .clk              (clk),
                .rst_n            (rst_n),
                .sfence_vma_i     (sfence_vma_i[c]),
                .asid_i           (asid_i[c]),
                .vm_enable_i      (vm_enable_i[c]),
                .ptw_fill_valid_i (ptw_fill_valid_i[c]),
                .ptw_fill_asid_i  (ptw_fill_asid_i[c]),
                .ptw_fill_vpn_i   (ptw_fill_vpn_i[c]),
                .ptw_fill_ppn_i   (ptw_fill_ppn_i[c]),
                .ptw_fill_perms_i (ptw_fill_perms_i[c]),
                .fetch_valid_i    (fetch_valid_i[c]),
                .fetch_pc_i       (fetch_pc_i[c]),
                .fetch_inst_i     (fetch_inst_i[c]),
                .soc_axi_arvalid_o(tile_arvalid[c]),
                .soc_axi_araddr_o (tile_araddr[c]),
                .soc_axi_arid_o   (tile_arid[c]),
                .soc_axi_arready_i(tile_arready[c]),
                .soc_axi_rvalid_i (tile_rvalid[c]),
                .soc_axi_raddr_i  (tile_raddr[c]),
                .soc_axi_rdata_i  (tile_rdata[c]),
                .core_stall_o     (core_stall_o[c]),
                .commit_valid_o   (commit_valid_o[c]),
                .mmu_page_fault_o (mmu_page_fault_o[c]),
                .l1d_load_hit_o   (tile_l1_hit[c])
            );
        end
    endgenerate

    // Round-robin crossbar arbiter + MOESI core-to-core intervention
    logic [1:0] rr_ptr;
    logic [1:0] grant_core;
    logic       any_req;

    always_comb begin
        any_req    = 1'b0;
        grant_core = rr_ptr;
        for (int i = 0; i < NUM_CORES; i++) begin
            logic [1:0] idx;
            idx = rr_ptr + 2'(i);
            if (tile_arvalid[idx] && !any_req) begin
                any_req    = 1'b1;
                grant_core = idx;
            end
        end
    end

    wire [7:0]  g_dir_idx   = tile_araddr[grant_core][13:6];
    wire [41:0] g_dir_tag   = tile_araddr[grant_core][55:14];
    wire        moesi_hit   = any_req &&
                              (dir[g_dir_idx].state != MOESI_I) &&
                              (dir[g_dir_idx].tag == g_dir_tag);

    assign mem_axi_arvalid_o = any_req && !moesi_hit;
    assign mem_axi_araddr_o  = tile_araddr[grant_core];
    assign mem_axi_arid_o    = {6'd0, grant_core};

    always_comb begin
        tile_arready = '0;
        if (any_req && (moesi_hit || mem_axi_arready_i)) begin
            tile_arready[grant_core] = 1'b1;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr_ptr <= 2'd0;
            for (int c_i = 0; c_i < NUM_CORES; c_i++) begin
                tile_rvalid[c_i] <= 1'b0;
                tile_raddr[c_i]  <= '0;
                tile_rdata[c_i]  <= '0;
            end
            for (int d = 0; d < 256; d++) dir[d] <= '0;
        end else begin
            for (int c_i = 0; c_i < NUM_CORES; c_i++) tile_rvalid[c_i] <= 1'b0;

            if (any_req && (moesi_hit || mem_axi_arready_i)) begin
                rr_ptr <= rr_ptr + 2'd1;
            end

            // 1-cycle MOESI direct core-to-core intervention on directory hit
            if (moesi_hit) begin
                tile_rvalid[grant_core]          <= 1'b1;
                tile_raddr[grant_core]           <= tile_araddr[grant_core];
                tile_rdata[grant_core]           <= dir[g_dir_idx].snoop_data;
                dir[g_dir_idx].sharers[grant_core] <= 1'b1;
                if (dir[g_dir_idx].state == MOESI_M) begin
                    dir[g_dir_idx].state <= MOESI_O; // Transition Modified -> Owned
                end else if (dir[g_dir_idx].state == MOESI_E) begin
                    dir[g_dir_idx].state <= MOESI_S; // Transition Exclusive -> Shared
                end
            end else if (mem_axi_rvalid_i) begin
                logic [1:0] dst;
                logic [7:0] f_idx;
                dst   = mem_axi_rid_i[1:0];
                f_idx = mem_axi_raddr_i[13:6];

                tile_rvalid[dst] <= 1'b1;
                tile_raddr[dst]  <= mem_axi_raddr_i;
                tile_rdata[dst]  <= mem_axi_rdata_i;

                dir[f_idx].state        <= MOESI_E;
                dir[f_idx].tag          <= mem_axi_raddr_i[55:14];
                dir[f_idx].sharers      <= (4'b0001 << dst);
                dir[f_idx].owner        <= dst;
                dir[f_idx].snoop_data   <= mem_axi_rdata_i;
            end
        end
    end

endmodule : riscv_quad_cluster
