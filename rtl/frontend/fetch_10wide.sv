// Fetch stage: reads up to DECODE_WIDTH sequential instructions per cycle,
// ends the bundle at the first control-transfer instruction and predicts it
// (TAGE for conditional branches, exact targets for JAL, a return-address
// stack for returns). The bundle is held in the fetch buffer until the
// rename stage accepts it. Bundles never cross a 4 KB page. When translation
// is on and pc has no usable TLB entry, fetch sends a single C_IWALK marker
// for pc and waits for the ROB to walk the page table and redirect it.
module fetch_10wide
    import riscv_mclass_pkg::*;
(
    input  logic                    clk,
    input  logic                    rst_n,

    input  logic                    flush_i,
    input  logic [XLEN-1:0]         redirect_pc_i,
    input  logic                    accept_i,        // rename consumed the fetch buffer

    // Instruction memory port (DECODE_WIDTH words starting at imem_addr_o)
    output logic [XLEN-1:0]         fetch_va_o,      // virtual pc, to the TLB
    input  logic [XLEN-1:0]         fetch_pa_i,      // its physical address
    input  logic                    fetch_ok_i,      // translation and PMP allow pc
    input  logic                    fetch_one_i,     // PMP allows only the first word
    output logic [XLEN-1:0]         imem_addr_o,
    input  logic [31:0]             imem_rdata_i    [DECODE_WIDTH],

    // Branch predictor
    output logic [XLEN-1:0]         bp_pc_o,
    input  logic                    bp_taken_i,
    output logic                    bp_spec_valid_o,
    output logic                    bp_spec_taken_o,

    // Fetch buffer
    output logic [DECODE_WIDTH-1:0] fb_valid_o,
    output logic [XLEN-1:0]         fb_pc_o         [DECODE_WIDTH],
    output logic [31:0]             fb_inst_o       [DECODE_WIDTH],
    output logic [DECODE_WIDTH-1:0] fb_pred_taken_o,
    output logic                    fb_iwalk_o,      // slot 0 is a C_IWALK marker
    output logic [XLEN-1:0]         fb_pred_npc_o   [DECODE_WIDTH]
);

    localparam int unsigned RAS_DEPTH = 8;

    logic [XLEN-1:0] pc;
    logic [XLEN-1:0] ras [RAS_DEPTH];
    logic [2:0]      ras_sp;

    // Bundle formation
    logic [DECODE_WIDTH-1:0] b_valid;
    logic [DECODE_WIDTH-1:0] b_taken;
    logic [XLEN-1:0]         b_npc [DECODE_WIDTH];
    logic [XLEN-1:0]         next_pc;
    logic                    ctl_found;
    logic                    ctl_is_branch;
    logic                    ras_push, ras_pop;
    logic [XLEN-1:0]         ras_push_val;

    function automatic logic is_link(input logic [4:0] r);
        return r == 5'd1 || r == 5'd5;
    endfunction

    logic iw_stall;     // a marker was sent; wait for the redirect

    assign fetch_va_o  = pc;
    assign imem_addr_o = fetch_pa_i;

    // PC of the first conditional branch in the bundle (predictor lookup)
    always_comb begin
        logic found;
        found   = 1'b0;
        bp_pc_o = pc;
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            if (!found && imem_rdata_i[i][6:0] inside {7'b1100011, 7'b1101111, 7'b1100111}) begin
                found   = 1'b1;
                bp_pc_o = pc + XLEN'(4 * i);
            end
        end
    end

    logic cut;
    always_comb begin
        b_valid       = '0;
        b_taken       = '0;
        next_pc       = pc + XLEN'(4 * DECODE_WIDTH);
        cut           = 1'b0;
        ctl_found     = 1'b0;
        ctl_is_branch = 1'b0;
        ras_push      = 1'b0;
        ras_pop       = 1'b0;
        ras_push_val  = '0;
        for (int i = 0; i < DECODE_WIDTH; i++) begin
            logic [31:0]     ins;
            logic [XLEN-1:0] ipc;
            ins      = imem_rdata_i[i];
            ipc      = pc + XLEN'(4 * i);
            b_npc[i] = ipc + 64'd4;
            if (!ctl_found && !cut && (ipc[63:12] != pc[63:12] || (fetch_one_i && i != 0))) begin
                cut     = 1'b1;          // the bundle stops at the end of the page
                next_pc = ipc;
            end
            if (!ctl_found && !cut) begin
                b_valid[i] = 1'b1;
                case (ins[6:0])
                    7'b1100011: begin  // conditional branch
                        ctl_found     = 1'b1;
                        ctl_is_branch = 1'b1;
                        b_taken[i]    = bp_taken_i;
                        if (bp_taken_i)
                            b_npc[i] = ipc + {{52{ins[31]}}, ins[7], ins[30:25], ins[11:8], 1'b0};
                    end
                    7'b1101111: begin  // JAL
                        ctl_found  = 1'b1;
                        b_taken[i] = 1'b1;
                        b_npc[i]   = ipc + {{44{ins[31]}}, ins[19:12], ins[20], ins[30:21], 1'b0};
                        if (is_link(ins[11:7])) begin
                            ras_push     = 1'b1;
                            ras_push_val = ipc + 64'd4;
                        end
                    end
                    7'b1100111: begin  // JALR
                        ctl_found = 1'b1;
                        if (is_link(ins[19:15]) && !(is_link(ins[11:7]) && ins[11:7] == ins[19:15])) begin
                            ras_pop    = 1'b1;
                            b_taken[i] = 1'b1;
                            b_npc[i]   = ras[ras_sp];
                        end
                        if (is_link(ins[11:7])) begin
                            ras_push     = 1'b1;
                            ras_push_val = ipc + 64'd4;
                        end
                    end
                    default: ;
                endcase
                if (ctl_found) next_pc = b_npc[i];
            end
        end
        if (iw_stall) begin
            b_valid       = '0;
            next_pc       = pc;
            ctl_is_branch = 1'b0;
            ras_push      = 1'b0;
            ras_pop       = 1'b0;
        end else if (!fetch_ok_i) begin
            b_valid       = '0;
            b_valid[0]    = 1'b1;     // the C_IWALK marker
            b_taken       = '0;
            next_pc       = pc;
            ctl_is_branch = 1'b0;
            ras_push      = 1'b0;
            ras_pop       = 1'b0;
        end
    end

    logic load;
    assign load            = !(|fb_valid_o) || accept_i;
    assign bp_spec_valid_o = load && !flush_i && ctl_is_branch;
    assign bp_spec_taken_o = bp_taken_i;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            pc              <= RESET_PC;
            ras_sp          <= '0;
            fb_valid_o      <= '0;
            fb_pred_taken_o <= '0;
            fb_iwalk_o      <= 1'b0;
            iw_stall        <= 1'b0;
            for (int i = 0; i < RAS_DEPTH; i++) ras[i] <= '0;
            for (int i = 0; i < DECODE_WIDTH; i++) begin
                fb_pc_o[i]       <= '0;
                fb_inst_o[i]     <= '0;
                fb_pred_npc_o[i] <= '0;
            end
        end else if (flush_i) begin
            pc         <= redirect_pc_i;
            fb_valid_o <= '0;
            fb_iwalk_o <= 1'b0;
            iw_stall   <= 1'b0;
        end else if (load) begin
            logic [2:0] sp;
            pc              <= next_pc;
            fb_valid_o      <= b_valid;
            fb_pred_taken_o <= b_taken;
            fb_iwalk_o      <= !iw_stall && !fetch_ok_i;
            if (!iw_stall && !fetch_ok_i) iw_stall <= 1'b1;
            for (int i = 0; i < DECODE_WIDTH; i++) begin
                fb_pc_o[i]       <= pc + XLEN'(4 * i);
                fb_inst_o[i]     <= (!fetch_ok_i) ? 32'd0 : imem_rdata_i[i];
                fb_pred_npc_o[i] <= b_npc[i];
            end
            sp = ras_sp;
            if (ras_pop) sp = sp - 3'd1;
            if (ras_push) begin
                sp      = sp + 3'd1;
                ras[sp] <= ras_push_val;
            end
            ras_sp <= sp;
        end
    end

endmodule : fetch_10wide
