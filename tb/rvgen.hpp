// Random RV64IM test-program generator for the BriansRISCV harness.
//
// Each hart gets its own code region with a random body of ALU, multiply /
// divide, load / store (private and shared data), CSR, branch, jump, call /
// return, counted-loop, trap-raising (ecall, ebreak, illegal, misaligned data)
// and interrupt-raising (timer, cross-hart software interrupt) sequences.
// A trap handler skips the faulting instruction and silences interrupts.
// When every hart is done, hart 0 writes the test finisher.
#pragma once
#include <cstdint>
#include <map>
#include <random>
#include <stdexcept>
#include <vector>

namespace rvgen {

constexpr uint64_t BOOT     = 0x80000000ULL;
constexpr uint64_t CODE     = 0x80010000ULL;  // + hart * 0x10000
constexpr uint64_t PRIV     = 0x80100000ULL;  // + hart * 0x10000
constexpr uint64_t SHARED   = 0x80200000ULL;
constexpr uint64_t SYNC     = 0x80300000ULL;
constexpr uint64_t CLINT    = 0x02000000ULL;
constexpr uint64_t UART     = 0x10000000ULL;
constexpr uint64_t FINISHER = 0x00100000ULL;

inline uint32_t R(unsigned f7, unsigned rs2, unsigned rs1, unsigned f3, unsigned rd, unsigned op) {
    return (f7 << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
inline uint32_t I(int32_t imm, unsigned rs1, unsigned f3, unsigned rd, unsigned op) {
    return (uint32_t(imm & 0xFFF) << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | op;
}
inline uint32_t S(int32_t imm, unsigned rs2, unsigned rs1, unsigned f3, unsigned op) {
    return (uint32_t((imm >> 5) & 0x7F) << 25) | (rs2 << 20) | (rs1 << 15) | (f3 << 12) |
           (uint32_t(imm & 31) << 7) | op;
}
inline uint32_t B(int32_t imm, unsigned rs2, unsigned rs1, unsigned f3) {
    return (uint32_t((imm >> 12) & 1) << 31) | (uint32_t((imm >> 5) & 0x3F) << 25) | (rs2 << 20) |
           (rs1 << 15) | (f3 << 12) | (uint32_t((imm >> 1) & 15) << 8) | (uint32_t((imm >> 11) & 1) << 7) | 0x63;
}
inline uint32_t U(uint32_t imm20, unsigned rd, unsigned op) { return (imm20 << 12) | (rd << 7) | op; }
inline uint32_t J(int32_t imm, unsigned rd) {
    return (uint32_t((imm >> 20) & 1) << 31) | (uint32_t((imm >> 1) & 0x3FF) << 21) |
           (uint32_t((imm >> 11) & 1) << 20) | (uint32_t((imm >> 12) & 0xFF) << 12) | (rd << 7) | 0x6F;
}
inline uint32_t CSR(unsigned csr, unsigned rs1, unsigned f3, unsigned rd) {
    return (csr << 20) | (rs1 << 15) | (f3 << 12) | (rd << 7) | 0x73;
}

// x26 loop counter, x27 address temp, x28/x31 trap handler, x29 shared base, x30 private base
constexpr unsigned POOL_MAX = 25;

class Program {
public:
    std::vector<uint32_t> code;
    uint64_t base;
    explicit Program(uint64_t b) : base(b) {}
    uint64_t pc() const { return base + 4 * code.size(); }
    size_t emit(uint32_t w) { code.push_back(w); return code.size() - 1; }
    void li(unsigned rd, uint64_t v) {
        int64_t s = int64_t(v);
        if (s >= INT32_MIN && s <= INT32_MAX) {
            int64_t hi = (s + 0x800) >> 12;
            int32_t lo = int32_t(s - (hi << 12));
            if (hi != 0) {
                emit(U(uint32_t(hi) & 0xFFFFF, rd, 0x37));
                emit(I(lo, rd, 0, rd, 0x1B));                // addiw
            } else {
                emit(I(lo, 0, 0, rd, 0x13));                 // addi
            }
            return;
        }
        int32_t lo = int32_t(sx12(s & 0xFFF));
        uint64_t rest = uint64_t((s - lo) >> 12);
        li(rd, rest);
        emit(I(12, rd, 1, rd, 0x13));                        // slli rd, rd, 12
        if (lo) emit(I(lo, rd, 0, rd, 0x13));
    }
    void patch_branch(size_t at, size_t target) {
        int32_t off = int32_t((target - at) * 4);
        uint32_t w = code[at];
        code[at] = B(off, (w >> 20) & 31, (w >> 15) & 31, (w >> 12) & 7);
    }
    void patch_jal(size_t at, size_t target) {
        code[at] = J(int32_t((target - at) * 4), (code[at] >> 7) & 31);
    }
    static int64_t sx12(int64_t v) { return (v << 52) >> 52; }
};

class Gen {
public:
    std::mt19937_64 rng;
    unsigned harts;
    explicit Gen(uint64_t seed, unsigned h) : rng(seed), harts(h) {}

    uint64_t r(uint64_t n) { return rng() % n; }
    bool p(unsigned pct) { return r(100) < pct; }
    unsigned reg() { return 1 + unsigned(r(POOL_MAX)); }
    unsigned src() { return p(8) ? 0 : reg(); }

    uint64_t value() {
        static const uint64_t special[] = {0, 1, ~0ULL, 0x8000000000000000ULL, 0x7FFFFFFFFFFFFFFFULL,
                                           0x80000000ULL, 0xFFFFFFFF80000000ULL, 0x7FFFFFFFULL,
                                           0xFFFFFFFFULL, 2, 3, 63, 64, 31, 32};
        if (p(30)) return special[r(sizeof(special) / sizeof(special[0]))];
        if (p(30)) return uint64_t(int64_t(int16_t(rng())));
        return rng();
    }

    // One straight-line instruction (no control flow); never writes `avoid`.
    // One random F/D instruction (or an FP CSR access / FS toggle).
    void fp_simple(Program& P, unsigned avoid) {
        auto fr = [&]() { return unsigned(r(32)); };
        auto rm = [&]() { return p(6) ? unsigned(5 + r(2)) : p(30) ? 7u : unsigned(r(5)); };   // 5,6 illegal
        unsigned d = unsigned(r(2)), rd = fr();
        unsigned x;
        do x = reg(); while (x == avoid);
        unsigned k = unsigned(r(100));
        auto OPFP = [&](unsigned f5, unsigned rs2, unsigned f3, unsigned rdd, unsigned rs1) {
            return R((f5 << 2) | d, rs2, rs1, f3, rdd, 0x53); };
        if (k < 30) {                                    // two-operand arithmetic
            static const unsigned f5s[] = {0, 1, 2, 3, 4, 4, 4, 5, 5};
            static const unsigned f3x[] = {9, 9, 9, 9, 0, 1, 2, 0, 1};    // 9: a rounding mode
            unsigned i = unsigned(r(9));
            P.emit(OPFP(f5s[i], fr(), f3x[i] == 9 ? rm() : f3x[i], rd, fr()));
        } else if (k < 40) {                             // FMA
            static const unsigned opc[] = {0x43, 0x47, 0x4B, 0x4F};
            P.emit((fr() << 27) | (d << 25) | (fr() << 20) | (fr() << 15) | (rm() << 12) | (rd << 7) | opc[r(4)]);
        } else if (k < 45) {                             // sqrt, fcvt between formats
            if (p(50)) P.emit(OPFP(11, 0, rm(), rd, fr()));
            else       P.emit(OPFP(8, d ? 0 : 1, rm(), rd, fr()));
        } else if (k < 55) {                             // compares, classify, moves to integer
            unsigned c = unsigned(r(4));
            if (c == 0) P.emit(OPFP(20, fr(), unsigned(r(3)), x, fr()));
            else if (c == 1) P.emit(OPFP(28, 0, 1, x, fr()));
            else if (c == 2) P.emit(OPFP(28, 0, 0, x, fr()));
            else P.emit(OPFP(24, unsigned(r(4)), rm(), x, fr()));
        } else if (k < 70) {                             // from integer
            if (p(50)) P.emit(OPFP(26, unsigned(r(4)), rm(), rd, src()));
            else       P.emit(OPFP(30, 0, 0, rd, src()));
        } else if (k < 85) {                             // FP loads and stores
            unsigned n = d ? 8 : 4;
            int32_t off = int32_t(r(2040 / n)) * int32_t(n);
            if (p(4)) off += 2;
            unsigned base = p(70) ? 30 : 29;
            if (p(50)) P.emit(I(off, base, d ? 3 : 2, rd, 0x07));
            else       P.emit(S(off, rd, base, d ? 3 : 2, 0x27));
        } else if (k < 95) {                             // fflags, frm, fcsr
            unsigned c = 1 + unsigned(r(3)), f3 = 1 + unsigned(r(3)) + (p(40) ? 4 : 0);
            unsigned sr = (f3 & 4) ? unsigned(r(32)) : src();
            P.emit(CSR(c, sr, f3, x));
        } else {                                         // mstatus.FS: mostly on, sometimes off
            P.li(27, 3ULL << 13);
            P.emit(CSR(0x300, 27, p(25) ? 3 : 2, 0));    // csrc / csrs
            if (p(50)) { P.li(27, 1ULL << 13); P.emit(CSR(0x300, 27, 2, 0)); }
        }
    }

    void simple(Program& P, unsigned hart, unsigned avoid = 0) {
        if (p(18)) { fp_simple(P, avoid); return; }
        unsigned rd;
        do rd = reg(); while (rd == avoid);
        unsigned k = unsigned(r(100));
        if (k < 22) {                                   // OP / OP-32
            static const unsigned f[][3] = {{0,0,0x33},{0x20,0,0x33},{0,1,0x33},{0,2,0x33},{0,3,0x33},
                                            {0,4,0x33},{0,5,0x33},{0x20,5,0x33},{0,6,0x33},{0,7,0x33},
                                            {0,0,0x3B},{0x20,0,0x3B},{0,1,0x3B},{0,5,0x3B},{0x20,5,0x3B}};
            auto& e = f[r(15)];
            P.emit(R(e[0], src(), src(), e[1], rd, e[2]));
        } else if (k < 40) {                            // OP-IMM / OP-IMM-32
            unsigned c = unsigned(r(13));
            int32_t imm = int32_t(r(4096)) - 2048;
            unsigned rs = src();
            switch (c) {
                case 0: P.emit(I(imm, rs, 0, rd, 0x13)); break;
                case 1: P.emit(I(imm, rs, 2, rd, 0x13)); break;
                case 2: P.emit(I(imm, rs, 3, rd, 0x13)); break;
                case 3: P.emit(I(imm, rs, 4, rd, 0x13)); break;
                case 4: P.emit(I(imm, rs, 6, rd, 0x13)); break;
                case 5: P.emit(I(imm, rs, 7, rd, 0x13)); break;
                case 6: P.emit(I(int32_t(r(64)), rs, 1, rd, 0x13)); break;
                case 7: P.emit(I(int32_t(r(64)), rs, 5, rd, 0x13)); break;
                case 8: P.emit(I(0x400 | int32_t(r(64)), rs, 5, rd, 0x13)); break;
                case 9: P.emit(I(imm, rs, 0, rd, 0x1B)); break;
                case 10: P.emit(I(int32_t(r(32)), rs, 1, rd, 0x1B)); break;
                case 11: P.emit(I(int32_t(r(32)), rs, 5, rd, 0x1B)); break;
                default: P.emit(I(0x400 | int32_t(r(32)), rs, 5, rd, 0x1B)); break;
            }
        } else if (k < 50) {                            // multiply / divide
            static const unsigned f64[] = {0,1,2,3,4,5,6,7}, f32[] = {0,4,5,6,7};
            if (p(65)) P.emit(R(1, src(), src(), f64[r(8)], rd, 0x33));
            else       P.emit(R(1, src(), src(), f32[r(5)], rd, 0x3B));
        } else if (k < 54) {                            // constants, LUI, AUIPC, fused LUI+ADDI
            unsigned c = unsigned(r(4));
            if (c == 0) P.li(rd, value());
            else if (c == 1) P.emit(U(uint32_t(rng()) & 0xFFFFF, rd, 0x37));
            else if (c == 2) P.emit(U(uint32_t(rng()) & 0xFFFFF, rd, 0x17));
            else { P.emit(U(uint32_t(rng()) & 0xFFFFF, rd, 0x37)); P.emit(I(int32_t(r(4096)) - 2048, rd, 0, rd, 0x13)); }
        } else if (k < 59) {                            // atomics on shared or private memory
            static const unsigned f5s[] = {0, 1, 2, 3, 4, 8, 12, 16, 20, 24, 28};
            unsigned f5 = f5s[r(11)], f3 = p(50) ? 2 : 3;
            unsigned n = f3 == 2 ? 4 : 8;
            int32_t off = int32_t(r(64 / n)) * int32_t(n);     // a few lines, so harts collide
            if (p(4)) off += 2;                                // misaligned -> trap
            P.emit(I(off, p(60) ? 29 : 30, 0, 27, 0x13));    // addi x27, base, off
            unsigned rs2 = f5 == 2 ? 0 : src();
            P.emit(R((f5 << 2) | unsigned(r(4)), rs2, 27, f3, rd, 0x2F));
        } else if (k < 66) {                            // loads
            static const unsigned f3s[] = {0,1,2,3,4,5,6};
            unsigned f3 = f3s[r(7)];
            unsigned n = 1u << (f3 & 3);
            int32_t off = int32_t(r(2040 / n)) * int32_t(n);
            if (p(4)) off += 1 + int32_t(r(n > 1 ? n - 1 : 1));   // misaligned -> trap
            P.emit(I(off, p(70) ? 30 : 29, f3, rd, 0x03));
        } else if (k < 76) {                            // stores
            unsigned f3 = unsigned(r(4));
            unsigned n = 1u << f3;
            int32_t off = int32_t(r(2040 / n)) * int32_t(n);
            if (p(4)) off += 1 + int32_t(r(n > 1 ? n - 1 : 1));
            P.emit(S(off, src(), p(70) ? 30 : 29, f3, 0x23));
        } else if (k < 84) {                            // CSR accesses
            static const unsigned csrs[] = {0x340, 0x341, 0x342, 0x343, 0x304, 0x300, 0xB02, 0xB00,
                                            0xC00, 0xC02, 0xF14, 0xF11, 0x301, 0x344, 0xC03, 0x323,
                                            0x180, 0x7C0, 0x302};
            unsigned c = csrs[r(sizeof(csrs) / sizeof(csrs[0]))];
            unsigned f3 = 1 + unsigned(r(3)) + (p(40) ? 4 : 0);
            unsigned s = (f3 & 4) ? unsigned(r(32)) : src();
            if (c == 0x300 && p(70)) { f3 = p(50) ? 6 : 7; s = 8; }   // toggle mstatus.MIE
            if (c == 0x304 && p(50)) {
                f3 = 2;
                do s = reg(); while (s == avoid);
                P.li(s, 0x888);
            }
            P.emit(CSR(c, s, f3, rd));
        } else if (k < 88) {                            // custom-0 IGDC swap
            P.emit(R(0, src(), src(), 0, rd, 0x0B));
        } else if (k < 92) {                            // MMIO reads (mtime, UART status)
            if (p(50)) { P.li(27, CLINT + 0xBFF8); P.emit(I(0, 27, 3, rd, 0x03)); }
            else       { P.li(27, UART); P.emit(I(5, 27, 4, rd, 0x03)); }
        } else if (k < 94) {                            // timer interrupt in a few hundred cycles
            P.li(27, CLINT + 0xBFF8);
            P.emit(I(0, 27, 3, rd, 0x03));
            P.emit(I(100 + int32_t(r(900)), rd, 0, rd, 0x13));
            P.li(27, CLINT + 0x4000 + 8 * hart);
            P.emit(S(0, rd, 27, 3, 0x23));
        } else if (k < 95) {                            // software interrupt to some hart
            P.li(27, CLINT + 4 * r(harts));
            P.emit(I(1, 0, 0, rd, 0x13));
            P.emit(S(0, rd, 27, 2, 0x23));
        } else {                                        // traps and system instructions
            static const uint32_t sys[] = {0x00000073, 0x00100073, 0x0000000F, 0x0000100F, 0x10500073,
                                           0x00000000, 0xFFFFFFFF, 0x0000007F, 0x30200073 ^ 0x1000,
                                           0x00004033 | (1u << 25) | (1u << 26), 0x0000003B | (2u << 12)};
            P.emit(sys[r(sizeof(sys) / sizeof(sys[0]))]);
        }
    }

    void block(Program& P, unsigned hart, unsigned n, unsigned avoid = 0) {
        for (unsigned i = 0; i < n; ++i) simple(P, hart, avoid);
    }

    void item(Program& P, unsigned hart, bool allow_loop) {
        unsigned k = unsigned(r(100));
        if (k < 70) {
            simple(P, hart);
        } else if (k < 80) {                            // forward conditional branch over a block
            static const unsigned f3s[] = {0, 1, 4, 5, 6, 7};
            size_t at = P.emit(B(0, src(), src(), f3s[r(6)]));
            block(P, hart, 1 + unsigned(r(5)));
            P.patch_branch(at, P.code.size());
        } else if (k < 84) {                            // JAL over a block
            static const unsigned rds[] = {0, 1, 5, 7};
            size_t at = P.emit(J(0, rds[r(4)]));
            block(P, hart, 1 + unsigned(r(4)));
            P.patch_jal(at, P.code.size());
        } else if (k < 88) {                            // AUIPC + JALR over a block (sometimes with bit 0 set)
            unsigned n = 1 + unsigned(r(4));
            int32_t off = int32_t(8 + 4 * n);
            // No misaligned variant: with the C extension any 2-byte aligned target is legal
            // and jalr clears bit 0, so instruction-address-misaligned cannot occur.
            if (p(10)) off += 1;                        // bit 0 is ignored
            static const unsigned rds[] = {0, 1, 5, 9};
            P.emit(U(0, 27, 0x17));
            P.emit(I(off, 27, 0, rds[r(4)], 0x67));
            block(P, hart, n);
        } else if (k < 92) {                            // call and return through x1 or x5
            unsigned link = p(50) ? 1 : 5;
            size_t call = P.emit(J(0, link));
            size_t skip = P.emit(J(0, 0));
            P.patch_jal(call, P.code.size());
            block(P, hart, 1 + unsigned(r(5)), link);
            P.emit(I(0, link, 0, 0, 0x67));             // jalr x0, 0(link)
            P.patch_jal(skip, P.code.size());
        } else if (allow_loop) {                        // counted loop
            P.li(26, 1 + r(24));
            size_t top = P.code.size();
            unsigned n = 2 + unsigned(r(10));
            for (unsigned i = 0; i < n; ++i) {
                if (p(15)) {
                    size_t at = P.emit(B(0, src(), src(), unsigned(r(2))));
                    block(P, hart, 1 + unsigned(r(3)));
                    P.patch_branch(at, P.code.size());
                } else {
                    simple(P, hart);
                }
            }
            P.emit(I(-1, 26, 0, 26, 0x13));
            size_t back = P.emit(B(0, 0, 26, 1));       // bne x26, x0, top
            P.patch_branch(back, top);
        } else {
            simple(P, hart);
        }
    }

    // Build the whole image: address -> 32-bit word
    std::map<uint64_t, uint32_t> build(unsigned items) {
        std::map<uint64_t, uint32_t> img;
        Program boot(BOOT);
        boot.emit(CSR(0xF14, 0, 2, 5));                 // csrr x5, mhartid
        boot.emit(I(16, 5, 1, 5, 0x13));                // slli x5, x5, 16
        boot.li(6, CODE);
        boot.emit(R(0, 6, 5, 0, 5, 0x33));              // add x5, x5, x6
        boot.emit(I(0, 5, 0, 0, 0x67));                 // jr x5
        put(img, boot);

        for (unsigned h = 0; h < harts; ++h) {
            Program P(CODE + 0x10000ULL * h);
            size_t set_tvec = P.code.size();
            const size_t tvec_len = 8;                  // li x31, handler (patched below)
            for (size_t i = 0; i < tvec_len; ++i) P.emit(0x00000013);
            P.emit(CSR(0x305, 31, 1, 0));               // csrw mtvec, x31
            P.li(30, PRIV + 0x10000ULL * h);
            P.li(29, SHARED);
            P.li(27, 1ULL << 13);
            P.emit(CSR(0x300, 27, 2, 0));               // mstatus.FS = Initial
            for (unsigned fx = 0; fx < 32; ++fx) {      // random FP registers, boxed or not
                P.li(27, p(40) ? (0xFFFFFFFF00000000ULL | uint32_t(rng())) : value());
                P.emit(R(0x79, 0, 27, 0, fx, 0x53));    // fmv.d.x
            }
            for (unsigned x = 1; x <= POOL_MAX; ++x) P.li(x, value());
            if (p(50)) P.emit(CSR(0x300, 8, 6, 0));     // csrsi mstatus, MIE
            if (p(50)) { P.li(27, 0x888); P.emit(CSR(0x304, 27, 2, 0)); }

            for (unsigned i = 0; i < items; ++i) item(P, h, true);

            P.emit(CSR(0x300, 8, 7, 0));                // csrci mstatus, MIE
            P.li(27, 1ULL << 17);
            P.emit(CSR(0x300, 27, 3, 0));               // csrc mstatus, MPRV (random code may set it)
            P.li(27, SYNC + 8 * h);
            P.emit(I(1, 0, 0, 26, 0x13));
            P.emit(S(0, 26, 27, 3, 0x23));              // sd 1, flag
            if (h == 0) {
                for (unsigned o = 1; o < harts; ++o) {
                    P.li(27, SYNC + 8 * o);
                    size_t top = P.emit(I(0, 27, 3, 26, 0x03));   // ld x26, 0(x27)
                    size_t br = P.emit(B(0, 0, 26, 0));           // beqz x26, top
                    P.patch_branch(br, top);
                }
                P.li(27, FINISHER);
                P.li(26, 0x5555);
                P.emit(S(0, 26, 27, 2, 0x23));
            }
            size_t spin = P.emit(J(0, 0));
            P.patch_jal(spin, spin);

            // trap handler: skip faulting instruction; silence interrupts
            uint64_t handler = P.pc();
            P.emit(CSR(0x342, 0, 2, 31));               // csrr x31, mcause
            size_t to_irq = P.emit(B(0, 0, 31, 4));     // blt x31, x0, irq
            P.emit(CSR(0x341, 0, 2, 31));
            P.emit(I(4, 31, 0, 31, 0x13));
            P.emit(CSR(0x341, 31, 1, 0));
            P.emit(0x30200073);
            P.patch_branch(to_irq, P.code.size());
            P.emit(CSR(0x344, 0, 1, 0));                // csrw mip, x0 (software-pending SSIP/STIP/SEIP)
            P.emit(I(1, 31, 1, 31, 0x13));              // slli x31, x31, 1
            P.emit(I(1, 31, 5, 31, 0x13));              // srli x31, x31, 1
            P.emit(I(7, 0, 0, 28, 0x13));               // li x28, 7
            size_t to_tmr = P.emit(B(0, 28, 31, 0));    // beq x31, x28, tmr
            P.li(28, CLINT + 4 * h);
            P.emit(S(0, 0, 28, 2, 0x23));               // sw x0, msip
            P.emit(0x30200073);
            P.patch_branch(to_tmr, P.code.size());
            P.li(28, CLINT + 0x4000 + 8 * h);
            P.emit(I(-1, 0, 0, 31, 0x13));
            P.emit(S(0, 31, 28, 3, 0x23));              // mtimecmp = -1
            P.emit(0x30200073);

            Program t(P.base);
            t.li(31, handler);
            while (t.code.size() < tvec_len) t.emit(0x00000013);
            if (t.code.size() != tvec_len) throw std::runtime_error("handler address does not fit");
            for (size_t i = 0; i < tvec_len; ++i) P.code[set_tvec + i] = t.code[i];
            if (P.code.size() * 4 > 0x10000) throw std::runtime_error("program too long");
            put(img, P);
        }
        return img;
    }

    static void put(std::map<uint64_t, uint32_t>& img, const Program& P) {
        for (size_t i = 0; i < P.code.size(); ++i) img[P.base + 4 * i] = P.code[i];
    }
};

}  // namespace rvgen
