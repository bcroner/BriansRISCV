// BriansRISCV cluster testbench.
//
//   Vriscv_quad_cluster +elf=prog.elf [+elf=...]    run ELF programs (riscv-tests, C)
//   Vriscv_quad_cluster +random=SEED [+count=N] [+items=N]
//                                                   run N random programs on every hart
// Every retired instruction is checked against the reference ISS.
#include <cinttypes>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include "Vriscv_quad_cluster.h"
#include "brv_harness.hpp"
#include "rvgen.hpp"

#ifndef BRV_NUM_CORES
#define BRV_NUM_CORES 4
#endif

static RunResult run_image(Harness& H, uint64_t tohost, uint64_t max_cycles) {
    auto ctx = std::make_unique<VerilatedContext>();
    auto top = std::make_unique<Vriscv_quad_cluster>(ctx.get());
    RunResult r = H.run(top.get(), tohost, max_cycles);
    top->final();
    return r;
}

static void report(const std::string& name, const RunResult& r) {
    printf("%-36s %s  cycles %8" PRIu64 "  retired %8" PRIu64 "  IPC(all harts) %5.2f  traps %5" PRIu64 "  irqs %4" PRIu64 "%s%s\n",
           name.c_str(), r.pass ? "PASS" : "FAIL", r.cycles, r.retired,
           r.cycles ? double(r.retired) / double(r.cycles) : 0.0, r.traps, r.irqs,
           r.pass ? "" : "  ", r.pass ? "" : r.why.c_str());
}

int main(int argc, char** argv) {
    std::vector<std::string> elfs;
    std::vector<std::pair<std::string, uint64_t>> bins;   // +bin=file@addr, loaded together
    long long seed = -1;
    unsigned count = 1, items = 300;
    uint64_t max_cycles = 2000000;
    bool verbose = false;
    unsigned trace_traps = 0, trace_commits = 0;
    std::string exit_on, input, input_after;
    uint64_t trace_from = 0;
    bool trace_mmio = false;
    auto unescape = [](std::string v) {
        std::string o;
        for (size_t i = 0; i < v.size(); ++i)
            if (v[i] == '\\' && i + 1 < v.size()) { char c = v[++i]; o += c == 'n' ? '\n' : c == 'r' ? '\r' : c; }
            else o += v[i];
        return o;
    };
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a.rfind("+elf=", 0) == 0) elfs.push_back(a.substr(5));
        else if (a.rfind("+bin=", 0) == 0) {
            std::string v = a.substr(5);
            size_t at = v.rfind('@');
            if (at == std::string::npos) { printf("+bin needs file@address\n"); return 2; }
            bins.push_back({v.substr(0, at), std::stoull(v.substr(at + 1), nullptr, 0)});
        }
        else if (a.rfind("+random=", 0) == 0) seed = std::stoll(a.substr(8));
        else if (a.rfind("+count=", 0) == 0) count = unsigned(std::stoul(a.substr(7)));
        else if (a.rfind("+items=", 0) == 0) items = unsigned(std::stoul(a.substr(7)));
        else if (a.rfind("+maxcycles=", 0) == 0) max_cycles = std::stoull(a.substr(11));
        else if (a == "+verbose") verbose = true;
        else if (a.rfind("+traps=", 0) == 0) trace_traps = unsigned(std::stoul(a.substr(7)));
        else if (a.rfind("+commits=", 0) == 0) trace_commits = unsigned(std::stoul(a.substr(9)));
        else if (a.rfind("+trace_from=", 0) == 0) trace_from = std::stoull(a.substr(12));
        else if (a == "+mmio") trace_mmio = true;
        else if (a.rfind("+exit_on=", 0) == 0) exit_on = unescape(a.substr(9));
        else if (a.rfind("+input=", 0) == 0) input = unescape(a.substr(7));
        else if (a.rfind("+input_after=", 0) == 0) input_after = unescape(a.substr(13));
    }
    if (elfs.empty() && bins.empty() && seed < 0) seed = 1;

    if (!bins.empty()) {
        Harness H(BRV_NUM_CORES);
        H.verbose = verbose;
        H.trace_traps = trace_traps;
        H.trace_commits = trace_commits;
        H.exit_on = exit_on;
        H.trace_from = trace_from;
        H.trace_mmio = trace_mmio;
        H.input = input;
        H.input_after = input_after;
        for (auto& b : bins)
            if (!H.load_bin(b.first, b.second)) { printf("cannot load %s\n", b.first.c_str()); return 2; }
        RunResult r = run_image(H, 0, max_cycles);
        report(bins[0].first.substr(bins[0].first.find_last_of('/') + 1), r);
        if (!r.uart.empty() && !verbose) printf("    uart: %s\n", r.uart.c_str());
        return r.pass ? 0 : 1;
    }

    unsigned failures = 0, runs = 0;
    uint64_t total_cycles = 0, total_retired = 0;

    for (auto& e : elfs) {
        Harness H(BRV_NUM_CORES);
        H.verbose = verbose;
        H.trace_traps = trace_traps;
        H.trace_commits = trace_commits;
        uint64_t tohost = 0;
        if (!H.load_elf(e, tohost)) { printf("cannot load %s\n", e.c_str()); return 2; }
        RunResult r = run_image(H, tohost, max_cycles);
        std::string name = e.substr(e.find_last_of('/') + 1);
        report(name, r);
        if (!r.uart.empty() && !verbose) printf("    uart: %s\n", r.uart.c_str());
        ++runs;
        failures += !r.pass;
        total_cycles += r.cycles;
        total_retired += r.retired;
    }

    if (seed >= 0) {
        for (unsigned k = 0; k < count; ++k) {
            Harness H(BRV_NUM_CORES);
            rvgen::Gen g(uint64_t(seed) + k, BRV_NUM_CORES);
            for (auto& kv : g.build(items)) H.add_word(kv.first, kv.second);
            RunResult r = run_image(H, 0, max_cycles);
            report("random seed " + std::to_string(uint64_t(seed) + k), r);
            ++runs;
            failures += !r.pass;
            total_cycles += r.cycles;
            total_retired += r.retired;
        }
    }

    printf("%u run(s), %u failure(s); %" PRIu64 " instructions checked in %" PRIu64 " cycles\n", runs, failures,
           total_retired, total_cycles);
    return failures ? 1 : 0;
}
