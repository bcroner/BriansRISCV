// BriansRISCV quad-core cluster.
//
//   * NUM_CORES tiles (core + L1D), each with hart id = its index
//   * a round-robin bus: one memory transaction per cycle (line refill, word
//     read or byte-masked write); every RAM store is broadcast to all L1Ds
//   * RAM at RAM_BASE (behavioral model, preloaded through load_*_i)
//   * CLINT at 0x0200_0000 (msip, mtimecmp, mtime), 16550-style UART transmit
//     register at 0x1000_0000, a test finisher at 0x0010_0000 (write 0x5555
//     to pass, (code << 16) | 0x3333 to fail), and an optional tohost word
//     for riscv-tests (tohost_addr_i, 0 = off)
// Some fields of the shared uop/ROB structs are unused in this module.
/* verilator lint_off UNUSEDSIGNAL */
module riscv_quad_cluster
    import riscv_mclass_pkg::*;
#(
    parameter int unsigned NUM_CORES = 4,
    parameter logic [63:0] RAM_BASE  = 64'h8000_0000,
    parameter logic [63:0] RAM_BYTES = 64'h0080_0000   // 8 MB
)(
    input  logic                    clk,
    input  logic                    rst_n,

    // Testbench memory preload (one doubleword per cycle)
    input  logic                    load_en_i,
    input  logic [63:0]             load_addr_i,
    input  logic [63:0]             load_data_i,
    input  logic [63:0]             tohost_addr_i,

    output logic                    exit_valid_o,
    output logic                    exit_src_o,      // 0 finisher, 1 tohost
    output logic [63:0]             exit_val_o,
    output logic                    uart_tx_valid_o,
    output logic [7:0]              uart_tx_data_o,

    // Per-core telemetry
    output logic [NUM_CORES-1:0]    core_stall_o,
    output logic [DECODE_WIDTH-1:0] commit_valid_o  [NUM_CORES],
    output logic [63:0]             minstret_o      [NUM_CORES]
);

    localparam int unsigned MEM_WORDS = 32'(RAM_BYTES / 8);
    localparam int unsigned MB        = $clog2(MEM_WORDS);
    localparam logic [63:0] CLINT     = 64'h0200_0000;
    localparam logic [63:0] UART      = 64'h1000_0000;
    localparam logic [63:0] FINISHER  = 64'h0010_0000;
    localparam int unsigned CB        = (NUM_CORES > 1) ? $clog2(NUM_CORES) : 1;

    logic [63:0] mem [MEM_WORDS];

`ifndef SYNTHESIS
    initial for (int i = 0; i < MEM_WORDS; i++) mem[i] = '0;
`endif

    function automatic logic in_ram(input logic [63:0] a);
        return a >= RAM_BASE && a < RAM_BASE + RAM_BYTES;
    endfunction

    function automatic logic [MB-1:0] widx(input logic [63:0] a);
        logic [63:0] off;
        off = a - RAM_BASE;
        return off[MB+2:3];
    endfunction

    // ---------------- tiles ----------------
    logic [XLEN-1:0]      imem_addr  [NUM_CORES];
    logic [31:0]          imem_rdata [NUM_CORES][DECODE_WIDTH];
    logic [NUM_CORES-1:0] t_req, t_we, t_line, t_gnt;
    logic [63:0]          t_addr  [NUM_CORES];
    logic [63:0]          t_wdata [NUM_CORES];
    logic [7:0]           t_wmask [NUM_CORES];
    logic [63:0]          bus_rdata;
    logic [511:0]         bus_rline;
    logic                 snoop_valid;
    logic [63:0]          snoop_addr, snoop_wdata;
    logic [7:0]           snoop_wmask;
    logic [NUM_CORES-1:0] msip;
    logic [63:0]          mtimecmp [NUM_CORES];
    logic [63:0]          mtime;

    genvar c;
    generate
        for (c = 0; c < NUM_CORES; c++) begin : gen_tile
            riscv_soc_tile #(
                .CORE_HART_ID(8'(c)),
                .RAM_BASE    (RAM_BASE),
                .RAM_BYTES   (RAM_BYTES)
            ) u_tile (
                .clk           (clk),
                .rst_n         (rst_n),
                .imem_addr_o   (imem_addr[c]),
                .imem_rdata_i  (imem_rdata[c]),
                .bus_req_o     (t_req[c]),
                .bus_we_o      (t_we[c]),
                .bus_line_o    (t_line[c]),
                .bus_addr_o    (t_addr[c]),
                .bus_wdata_o   (t_wdata[c]),
                .bus_wmask_o   (t_wmask[c]),
                .bus_gnt_i     (t_gnt[c]),
                .bus_rdata_i   (bus_rdata),
                .bus_rline_i   (bus_rline),
                .snoop_valid_i (snoop_valid),
                .snoop_addr_i  (snoop_addr),
                .snoop_wdata_i (snoop_wdata),
                .snoop_wmask_i (snoop_wmask),
                .irq_msip_i    (msip[c]),
                .irq_mtip_i    (mtime >= mtimecmp[c]),
                .irq_meip_i    (1'b0),
                .core_stall_o  (core_stall_o[c]),
                .commit_valid_o(commit_valid_o[c]),
                .minstret_o    (minstret_o[c])
            );
        end
    endgenerate

    // ---------------- instruction fetch ports ----------------
    always_comb begin
        for (int i = 0; i < NUM_CORES; i++)
            for (int j = 0; j < DECODE_WIDTH; j++) begin
                logic [63:0] a, d;
                a = imem_addr[i] + 64'(4 * j);
                d = in_ram(a) ? mem[widx(a)] : 64'd0;
                imem_rdata[i][j] = a[2] ? d[63:32] : d[31:0];
            end
    end

    // ---------------- bus arbitration ----------------
    logic [CB-1:0] rr;
    logic [CB-1:0] g;
    logic          any;

    always_comb begin
        any = 1'b0;
        g   = rr;
        for (int i = 0; i < NUM_CORES; i++) begin
            int unsigned k;
            k = (int'(rr) + i) % NUM_CORES;
            if (!any && t_req[k]) begin
                any = 1'b1;
                g   = CB'(k);
            end
        end
        t_gnt = '0;
        if (any) t_gnt[g] = 1'b1;
    end

    wire [63:0] ga = t_addr[g];

    function automatic logic [63:0] mmio_read(input logic [63:0] a);
        logic [63:0] off;
        logic [63:0] r;
        r   = '0;
        off = a - CLINT;
        if (a >= CLINT && a < CLINT + 64'h1_0000) begin
            if (off < 64'h4000) begin
                for (int h = 0; h < NUM_CORES; h++)
                    if (64'(h) / 64'd2 == (off >> 3)) r[(h % 2) * 32] = msip[h];
            end else if (off == 64'hBFF8) begin
                r = mtime;
            end else if (off < 64'hBFF8) begin
                for (int h = 0; h < NUM_CORES; h++)
                    if (64'(h) == ((off - 64'h4000) >> 3)) r = mtimecmp[h];
            end
        end else if (a >= UART && a < UART + 64'h100 && a[7:3] == 5'd0) begin
            r = 64'h60 << 40;  // LSR: transmitter empty
        end
        return r;
    endfunction

    always_comb begin
        bus_rdata = in_ram(ga) ? mem[widx(ga)] : mmio_read(ga);
        for (int w = 0; w < 8; w++) begin
            logic [63:0] la;
            la = {ga[63:6], 6'd0} + 64'(8 * w);
            bus_rline[w*64 +: 64] = in_ram(la) ? mem[widx(la)] : 64'd0;
        end
        snoop_valid = any && t_we[g] && in_ram(ga);
        snoop_addr  = ga;
        snoop_wdata = t_wdata[g];
        snoop_wmask = t_wmask[g];
    end

    // ---------------- writes, devices, timer ----------------
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rr              <= '0;
            mtime           <= '0;
            msip            <= '0;
            exit_valid_o    <= 1'b0;
            exit_src_o      <= 1'b0;
            exit_val_o      <= '0;
            uart_tx_valid_o <= 1'b0;
            uart_tx_data_o  <= '0;
            for (int h = 0; h < NUM_CORES; h++) mtimecmp[h] <= '1;
        end else begin
            mtime           <= mtime + 64'd1;
            exit_valid_o    <= 1'b0;
            uart_tx_valid_o <= 1'b0;
            if (any) rr <= CB'((int'(g) + 1) % NUM_CORES);

            if (any && t_we[g]) begin
                logic [63:0] wd, off;
                logic [7:0]  wm;
                wd  = t_wdata[g];
                wm  = t_wmask[g];
                off = ga - CLINT;
                if (in_ram(ga)) begin
                    if (tohost_addr_i != 64'd0 && ga == tohost_addr_i && wm[0] && wd[31:0] != 32'd0) begin
                        exit_valid_o <= 1'b1;
                        exit_src_o   <= 1'b1;
                        exit_val_o   <= {32'd0, wd[31:0]};
                    end
                end else if (ga >= CLINT && ga < CLINT + 64'h1_0000) begin
                    if (off < 64'h4000) begin
                        for (int h = 0; h < NUM_CORES; h++)
                            if (64'(h) / 64'd2 == (off >> 3) && wm[(h % 2) * 4]) msip[h] <= wd[(h % 2) * 32];
                    end else if (off < 64'hBFF8) begin
                        for (int h = 0; h < NUM_CORES; h++)
                            if (64'(h) == ((off - 64'h4000) >> 3))
                                for (int b = 0; b < 8; b++)
                                    if (wm[b]) mtimecmp[h][b*8 +: 8] <= wd[b*8 +: 8];
                    end
                end else if (ga == UART && wm[0]) begin
                    uart_tx_valid_o <= 1'b1;
                    uart_tx_data_o  <= wd[7:0];
                end else if (ga == FINISHER && wm[0]) begin
                    if (wd[15:0] == 16'h5555 || wd[15:0] == 16'h3333) begin
                        exit_valid_o <= 1'b1;
                        exit_src_o   <= 1'b0;
                        exit_val_o   <= (wd[15:0] == 16'h5555) ? 64'd0 : {48'd0, wd[31:16]};
                    end
                end
            end
        end
    end

    // RAM writes (no reset: the image is preloaded before reset is released)
    always_ff @(posedge clk) begin
        if (load_en_i) begin
            if (in_ram(load_addr_i)) mem[widx(load_addr_i)] <= load_data_i;
        end else if (any && t_we[g] && in_ram(ga)) begin
            for (int b = 0; b < 8; b++)
                if (t_wmask[g][b]) mem[widx(ga)][b*8 +: 8] <= t_wdata[g][b*8 +: 8];
        end
    end

endmodule : riscv_quad_cluster
/* verilator lint_on UNUSEDSIGNAL */
