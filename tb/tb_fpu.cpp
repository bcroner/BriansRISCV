// Stand-alone check of rtl/backend/fpu.sv against the reference ISS's
// floating point (Berkeley SoftFloat, RISC-V rules).
//
//   Vfpu [+count=N] [+seed=S] [+op=NAME]
//
// Every RV64F/D arithmetic, conversion, compare, sign-injection, classify,
// move and FMA instruction, in all five rounding modes, on random and
// edge-case operands (zeros, infinities, quiet and signaling NaNs,
// subnormals, extremes, near-halfway values, badly NaN-boxed singles).
// Compares the result and the exception flags.
#include <cinttypes>
#include <cstdio>
#include <memory>
#include <random>
#include <string>
#include <vector>

#include "Vfpu.h"
#include "rv64_iss.hpp"
#include "verilated.h"

struct Op { const char* name; uint32_t enc; bool uses_rm; bool int_dest; int nsrc; bool int_src; };

static std::vector<Op> ops() {
    std::vector<Op> v;
    auto R = [](unsigned f7, unsigned rs2, unsigned f3) {
        return (f7 << 25) | (rs2 << 20) | (1u << 15) | (f3 << 12) | (4u << 7) | 0x53u; };
    auto F = [](unsigned opc, unsigned fmt) {
        return (3u << 27) | (fmt << 25) | (2u << 20) | (1u << 15) | (4u << 7) | opc; };
    for (unsigned d = 0; d < 2; ++d) {
        const char* s = d ? ".d" : ".s";
        static std::vector<std::string> names;   // keep the strings alive
        auto N = [&](const char* b) { names.push_back(std::string(b) + s); return names.back().c_str(); };
        names.reserve(200);
        v.push_back({N("fadd"),  R(0x00 | d, 2, 0), true,  false, 2, false});
        v.push_back({N("fsub"),  R(0x04 | d, 2, 0), true,  false, 2, false});
        v.push_back({N("fmul"),  R(0x08 | d, 2, 0), true,  false, 2, false});
        v.push_back({N("fdiv"),  R(0x0C | d, 2, 0), true,  false, 2, false});
        v.push_back({N("fsqrt"), R(0x2C | d, 0, 0), true,  false, 1, false});
        v.push_back({N("fsgnj"), R(0x10 | d, 2, 0), false, false, 2, false});
        v.push_back({N("fsgnjn"),R(0x10 | d, 2, 1), false, false, 2, false});
        v.push_back({N("fsgnjx"),R(0x10 | d, 2, 2), false, false, 2, false});
        v.push_back({N("fmin"),  R(0x14 | d, 2, 0), false, false, 2, false});
        v.push_back({N("fmax"),  R(0x14 | d, 2, 1), false, false, 2, false});
        v.push_back({N("fcvt.from_other"), R(0x20 | d, d ? 0 : 1, 0), true, false, 1, false});
        v.push_back({N("fle"),   R(0x50 | d, 2, 0), false, true,  2, false});
        v.push_back({N("flt"),   R(0x50 | d, 2, 1), false, true,  2, false});
        v.push_back({N("feq"),   R(0x50 | d, 2, 2), false, true,  2, false});
        v.push_back({N("fcvt.w"),  R(0x60 | d, 0, 0), true, true, 1, false});
        v.push_back({N("fcvt.wu"), R(0x60 | d, 1, 0), true, true, 1, false});
        v.push_back({N("fcvt.l"),  R(0x60 | d, 2, 0), true, true, 1, false});
        v.push_back({N("fcvt.lu"), R(0x60 | d, 3, 0), true, true, 1, false});
        v.push_back({N("fcvt.from_w"),  R(0x68 | d, 0, 0), true, false, 0, true});
        v.push_back({N("fcvt.from_wu"), R(0x68 | d, 1, 0), true, false, 0, true});
        v.push_back({N("fcvt.from_l"),  R(0x68 | d, 2, 0), true, false, 0, true});
        v.push_back({N("fcvt.from_lu"), R(0x68 | d, 3, 0), true, false, 0, true});
        v.push_back({N("fmv.x"),   R(0x70 | d, 0, 0), false, true, 1, false});
        v.push_back({N("fclass"),  R(0x70 | d, 0, 1), false, true, 1, false});
        v.push_back({N("fmv.from_x"), R(0x78 | d, 0, 0), false, false, 0, true});
        v.push_back({N("fmadd"),  F(0x43, d), true, false, 3, false});
        v.push_back({N("fmsub"),  F(0x47, d), true, false, 3, false});
        v.push_back({N("fnmsub"), F(0x4B, d), true, false, 3, false});
        v.push_back({N("fnmadd"), F(0x4F, d), true, false, 3, false});
    }
    return v;
}

struct Gen {
    std::mt19937_64 r;
    explicit Gen(uint64_t s) : r(s) {}
    uint64_t u() { return r(); }
    unsigned k(unsigned n) { return unsigned(r() % n); }
    uint64_t d64() {
        static const uint64_t sp[] = {0, 1ULL << 63, 0x7FF0000000000000ULL, 0xFFF0000000000000ULL,
            0x7FF8000000000000ULL, 0x7FF4000000000000ULL, 0x0000000000000001ULL, 0x000FFFFFFFFFFFFFULL,
            0x0010000000000000ULL, 0x7FEFFFFFFFFFFFFFULL, 0x3FF0000000000000ULL, 0xBFF0000000000000ULL,
            0x3FE0000000000000ULL, 0x4000000000000000ULL, 0x43E0000000000000ULL, 0xC3E0000000000000ULL,
            0x41E0000000000000ULL, 0xC1E0000000000000ULL, 0x3FF8000000000000ULL, 0x8010000000000000ULL};
        switch (k(6)) {
            case 0: case 1: return sp[k(20)];
            case 2: return (u() & 0x800FFFFFFFFFFFFFULL) | (uint64_t(0x3F0 + k(32)) << 52);   // near 1.0
            case 3: return (u() & 0x800FFFFFFFFFFFFFULL) | (uint64_t(k(3)) << 52);             // tiny
            case 4: return (u() & 0x800FFFFFFFFFFFFFULL) | (uint64_t(0x7FC + k(3)) << 52);     // huge
            default: return u();
        }
    }
    uint64_t s32() {
        static const uint32_t sp[] = {0, 0x80000000u, 0x7F800000u, 0xFF800000u, 0x7FC00000u, 0x7FA00000u,
            1, 0x007FFFFF, 0x00800000, 0x7F7FFFFF, 0x3F800000, 0xBF800000, 0x3F000000, 0x4F000000,
            0xCF000000, 0x5F000000, 0xDF000000, 0x3FC00000, 0x4F800000, 0x80800000};
        uint32_t v;
        switch (k(6)) {
            case 0: case 1: v = sp[k(20)]; break;
            case 2: v = uint32_t((u() & 0x807FFFFF) | (uint64_t(0x78 + k(16)) << 23)); break;
            case 3: v = uint32_t((u() & 0x807FFFFF) | (uint64_t(k(3)) << 23)); break;
            case 4: v = uint32_t((u() & 0x807FFFFF) | (uint64_t(0xFC + k(3)) << 23)); break;
            default: v = uint32_t(u()); break;
        }
        if (k(40) == 0) return u() & 0x7FFFFFFFFFFFFFFFULL;        // not NaN-boxed
        return 0xFFFFFFFF00000000ULL | v;
    }
    uint64_t ival() {
        static const uint64_t sp[] = {0, 1, ~0ULL, 0x7FFFFFFFFFFFFFFFULL, 0x8000000000000000ULL, 0x7FFFFFFF,
                                      0x80000000, 0xFFFFFFFF, 0xFFFFFFFF80000000ULL, 0x0020000000000001ULL};
        if (k(3) == 0) return sp[k(10)];
        if (k(2)) return uint64_t(int64_t(int32_t(u())));
        return u() >> k(64);
    }
};

int main(int argc, char** argv) {
    uint64_t count = 200000, seed = 1;
    std::string only;
    for (int i = 1; i < argc; ++i) {
        std::string a = argv[i];
        if (a.rfind("+count=", 0) == 0) count = std::stoull(a.substr(7));
        else if (a.rfind("+seed=", 0) == 0) seed = std::stoull(a.substr(6));
        else if (a.rfind("+op=", 0) == 0) only = a.substr(4);
    }
    auto ctx = std::make_unique<VerilatedContext>();
    auto top = std::make_unique<Vfpu>(ctx.get());
    auto tick = [&]() { top->clk = 0; top->eval(); top->clk = 1; top->eval(); };
    top->rst_n = 0; top->start_i = 0; top->flush_i = 0; tick(); top->rst_n = 1; tick();

    iss::Memory mem(4096);
    iss::Hart h;
    h.mem = &mem;
    h.fs = 1;
    Gen g(seed);
    auto table = ops();
    uint64_t fails = 0, runs = 0;
    std::vector<uint64_t> per(table.size(), 0);
    for (uint64_t n = 0; n < count; ++n) {
        size_t oi = g.k(unsigned(table.size()));
        const Op& op = table[oi];
        if (!only.empty() && only != op.name) continue;
        bool d = (op.enc >> 25) & 1;
        unsigned rm = op.uses_rm ? g.k(5) : ((op.enc >> 12) & 7);
        uint32_t enc = op.uses_rm ? ((op.enc & ~(7u << 12)) | (rm << 12)) : op.enc;
        // fcvt.from_other reads the other format
        bool src_other = std::string(op.name).find("from_other") != std::string::npos;
        bool sd = src_other ? !d : d;
        uint64_t a = sd ? g.d64() : g.s32(), b = d ? g.d64() : g.s32(), c = d ? g.d64() : g.s32();
        if (g.k(8) == 0) b = a ^ (g.u() & (d ? 3 : 3));                  // near-equal operands
        uint64_t xi = g.ival();
        h.f[1] = a; h.f[2] = b; h.f[3] = c; h.x[1] = xi; h.frm = rm;
        iss::Outcome o;
        if (!h.fp_exec(enc, o)) { printf("reference rejects %s %08x\n", op.name, enc); return 2; }
        uint64_t want = op.int_dest ? o.rd_val : o.f_val;
        unsigned wflags = o.fflags_or;

        top->op_i = enc; top->rm_i = rm; top->a_i = a; top->b_i = b; top->c_i = c; top->x_i = xi;
        top->start_i = 1;
        int cyc = 0;
        top->eval();
        while (!top->done_o && cyc < 200) { tick(); ++cyc; }
        uint64_t got = top->result_o;
        unsigned gflags = top->flags_o;
        tick();                       // the head retires; the unit returns to idle
        top->start_i = 0;
        tick();
        ++runs; ++per[oi];
        if (!top->done_o && cyc >= 200) { printf("%s: no result\n", op.name); return 1; }
        if (got != want || gflags != wflags) {
            if (fails < 30)
                printf("MISMATCH %-16s rm %u a %016" PRIx64 " b %016" PRIx64 " c %016" PRIx64 " x %016" PRIx64
                       "\n    rtl %016" PRIx64 " flags %02x   ref %016" PRIx64 " flags %02x\n",
                       op.name, rm, a, b, c, xi, got, gflags, want, wflags);
            ++fails;
        }
    }
    printf("%" PRIu64 " operations, %" PRIu64 " mismatches\n", runs, fails);
    top->final();
    return fails ? 1 : 0;
}
