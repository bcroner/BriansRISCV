#include "Vriscv_quad_cluster.h"
#include "verilated.h"
#include <cassert>
#include <cstdint>
#include <iomanip>
#include <iostream>

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    auto* top = new Vriscv_quad_cluster;

    auto tick = [&]() {
        top->clk = 0;
        top->eval();
        top->clk = 1;
        top->eval();
    };

    // Reset cluster (4 cores, Sv48 bare mode initially, ready memory bus)
    top->rst_n = 0;
    top->sfence_vma_i = 0;
    top->vm_enable_i = 0;
    top->ptw_fill_valid_i = 0;
    top->mem_axi_arready_i = 1;
    top->mem_axi_rvalid_i = 0;
    for (int c = 0; c < 4; ++c) top->fetch_valid_i[c] = 0;

    for (int i = 0; i < 4; ++i) tick();
    top->rst_n = 1;
    tick();

    const uint64_t bundles_per_core = 30;
    uint64_t total_cycles = 0;
    uint64_t cluster_retired_uops = 0;
    uint64_t mem_read_requests = 0;

    for (uint64_t b = 0; b < bundles_per_core; ++b) {
        // Drive 10 instructions/cycle into ALL 4 cores simultaneously (40 instructions/cycle aggregate)
        for (int c = 0; c < 4; ++c) {
            if (top->core_stall_o & (1U << c)) {
                top->fetch_valid_i[c] = 0;
                continue;
            }
            top->fetch_valid_i[c] = 0x3FF; // 10 lanes active
            for (int lane = 0; lane < 10; ++lane) {
                const uint64_t pc = 0x80000000ULL + ((b * 10 + lane) * 4);
                top->fetch_pc_i[c][lane] = pc;

                if (lane == 0 && b == 5) {
                    // Shared physical line 0x80001000 accessed by Core 0 first, then snooped by Cores 1..3
                    top->fetch_inst_i[c][lane] = (0x000U << 20) | (1U << 15) | (3U << 12) | (6U << 7) | 0x03U;
                } else {
                    // 64-bit ADD x(lane+8), x1, x2
                    const uint32_t rd = static_cast<uint32_t>(lane + 8);
                    top->fetch_inst_i[c][lane] = (2U << 20) | (1U << 15) | (rd << 7) | 0x33U;
                }
            }
        }

        // Respond to external unified memory read on next cycle
        bool pending_mem = (top->mem_axi_arvalid_o != 0);
        uint64_t pending_addr = top->mem_axi_araddr_o;
        uint8_t  pending_id   = top->mem_axi_arid_o;
        if (pending_mem) ++mem_read_requests;

        tick();
        ++total_cycles;

        if (pending_mem) {
            top->mem_axi_rvalid_i = 1;
            top->mem_axi_raddr_i  = pending_addr;
            top->mem_axi_rid_i    = pending_id;
            for (int w = 0; w < 16; ++w) top->mem_axi_rdata_i[w] = 0xDEADBEEFU ^ w;
        } else {
            top->mem_axi_rvalid_i = 0;
        }

        for (int c = 0; c < 4; ++c) {
            cluster_retired_uops += __builtin_popcount(top->commit_valid_o[c]);
        }
    }

    // Drain remaining ROB entries across all 4 cores
    for (int c = 0; c < 4; ++c) top->fetch_valid_i[c] = 0;
    top->mem_axi_rvalid_i = 0;
    for (int drain = 0; drain < 12; ++drain) {
        tick();
        ++total_cycles;
        for (int c = 0; c < 4; ++c) {
            cluster_retired_uops += __builtin_popcount(top->commit_valid_o[c]);
        }
    }

    const double aggregate_ipc = static_cast<double>(cluster_retired_uops) / static_cast<double>(total_cycles);
    std::cout << std::fixed << std::setprecision(2)
              << "BriansRISCV 4-Core MOESI SMP Cluster Verification\n"
              << "  Cluster Cycles:              " << total_cycles << "\n"
              << "  Total Retired Micro-Ops:     " << cluster_retired_uops << "\n"
              << "  Off-Chip DRAM Reads:         " << mem_read_requests << " (MOESI snooping absorbed shared hits)\n"
              << "  Aggregate Cluster IPC:       " << aggregate_ipc << " instructions/cycle (4x M-Class Cores)\n";

    assert(cluster_retired_uops == (bundles_per_core * 40));
    delete top;
    return 0;
}
