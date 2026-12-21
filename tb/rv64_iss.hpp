// Reference instruction-set simulator for the BriansRISCV verification harness.
//
// Implements exactly the architecture the RTL claims: RV64IMA + Zicsr +
// Zifencei, machine mode only, the custom-0 IGDC bit-block swap, precise
// traps, MRET, and the same CSR set (unimplemented CSRs trap as illegal).
// The harness steps one Hart per retired instruction reported by the RTL and
// compares the results.
#pragma once
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace iss {

struct Memory {
    uint64_t base = 0x80000000ULL;
    std::vector<uint8_t> bytes;
    explicit Memory(uint64_t size) : bytes(size, 0) {}
    bool in_ram(uint64_t a, unsigned n) const { return a >= base && a - base + n <= bytes.size(); }
    uint64_t read(uint64_t a, unsigned n) const {
        uint64_t v = 0;
        for (unsigned i = 0; i < n; ++i) v |= uint64_t(bytes[a - base + i]) << (8 * i);
        return v;
    }
    void write(uint64_t a, unsigned n, uint64_t v) {
        for (unsigned i = 0; i < n; ++i) bytes[a - base + i] = uint8_t(v >> (8 * i));
    }
};

struct Outcome {
    bool trap = false;
    uint64_t cause = 0, tval = 0;
    bool rd_we = false;
    unsigned rd = 0;
    uint64_t rd_val = 0;
    bool nondet = false;          // value comes from outside the model (MMIO, mcycle, mip)
    bool is_load = false, is_store = false;
    bool amo = false, sc = false;     // AMO read-modify-write; SC (result taken from the RTL)
    uint64_t maddr = 0, mdata = 0;
    unsigned msize = 0;
    uint64_t npc = 0;
    bool wrote_minstret = false;
    // deferred side effects
    bool csr_we = false;
    unsigned csr_addr = 0;
    uint64_t csr_val = 0;
    bool mret = false;
};

static inline int64_t sx(uint64_t v, unsigned bits) {
    return int64_t(v << (64 - bits)) >> (64 - bits);
}

static inline uint64_t igdc_block_swap64(uint64_t w, unsigned k) {
    unsigned bs = 1u << (k & 7);
    uint64_t r = w;
    if (bs <= 32)
        for (unsigned b = 0; b < bs; ++b) {
            uint64_t lo = (w >> b) & 1, hi = (w >> (b + bs)) & 1;
            r = (r & ~(1ULL << b)) | (hi << b);
            r = (r & ~(1ULL << (b + bs))) | (lo << (b + bs));
        }
    return r;
}

struct Hart {
    Memory* mem = nullptr;
    unsigned hartid = 0;
    uint64_t x[32] = {0};
    uint64_t pc = 0x80000000ULL;
    bool mie_bit = false, mpie_bit = false;
    uint64_t mie = 0, mtvec = 0, mscratch = 0, mepc = 0, mcause = 0, mtval = 0, minstret = 0;
    uint64_t mcycle_shadow = 0;  // last value seen from the RTL

    static constexpr uint64_t MISA = (2ULL << 62) | (1ULL << 0) | (1ULL << 8) | (1ULL << 12);

    uint32_t fetch() const { return mem->in_ram(pc, 4) ? uint32_t(mem->read(pc, 4)) : 0; }

    static bool csr_exists(unsigned a) {
        switch (a) {
            case 0x300: case 0x301: case 0x304: case 0x305: case 0x340: case 0x341: case 0x342:
            case 0x343: case 0x344: case 0xB00: case 0xB02: case 0xC00: case 0xC02:
            case 0xF11: case 0xF12: case 0xF13: case 0xF14: case 0xF15: return true;
            default: break;
        }
        return (a >= 0xB03 && a <= 0xB1F) || (a >= 0xC03 && a <= 0xC1F) || (a >= 0x323 && a <= 0x33F);
    }
    static bool csr_nondet(unsigned a) { return a == 0xB00 || a == 0xC00 || a == 0x344; }

    uint64_t csr_read(unsigned a) const {
        switch (a) {
            case 0x300: return (3ULL << 11) | (uint64_t(mpie_bit) << 7) | (uint64_t(mie_bit) << 3);
            case 0x301: return MISA;
            case 0x304: return mie;
            case 0x305: return mtvec;
            case 0x340: return mscratch;
            case 0x341: return mepc;
            case 0x342: return mcause;
            case 0x343: return mtval;
            case 0xB00: case 0xC00: return mcycle_shadow;
            case 0xB02: case 0xC02: return minstret;
            case 0xF14: return hartid;
            default: return 0;
        }
    }

    void csr_write(unsigned a, uint64_t v) {
        switch (a) {
            case 0x300: mie_bit = (v >> 3) & 1; mpie_bit = (v >> 7) & 1; break;
            case 0x304: mie = v & ((1ULL << 11) | (1ULL << 7) | (1ULL << 3)); break;
            case 0x305: mtvec = (v & ~3ULL) | (v & 1); break;
            case 0x340: mscratch = v; break;
            case 0x341: mepc = v & ~3ULL; break;
            case 0x342: mcause = v; break;
            case 0x343: mtval = v; break;
            case 0xB02: minstret = v; break;
            default: break;
        }
    }

    // Execute the instruction at pc without committing architectural state.
    Outcome execute(uint32_t in) const {
        Outcome o;
        o.npc = pc + 4;
        auto ill = [&]() { o.trap = true; o.cause = 2; o.tval = in; return o; };
        unsigned op = in & 0x7F, rd = (in >> 7) & 31, f3 = (in >> 12) & 7, rs1 = (in >> 15) & 31,
                 rs2 = (in >> 20) & 31, f7 = in >> 25;
        uint64_t a = x[rs1], b = x[rs2];
        int64_t immI = sx(in >> 20, 12);
        int64_t immS = sx(((in >> 25) << 5) | ((in >> 7) & 31), 12);
        int64_t immB = sx((((in >> 31) & 1) << 12) | (((in >> 7) & 1) << 11) | (((in >> 25) & 63) << 5) |
                          (((in >> 8) & 15) << 1), 13);
        int64_t immU = sx(in & 0xFFFFF000u, 32);
        int64_t immJ = sx((((in >> 31) & 1) << 20) | (((in >> 12) & 0xFF) << 12) | (((in >> 20) & 1) << 11) |
                          (((in >> 21) & 0x3FF) << 1), 21);
        auto wr = [&](uint64_t v) { o.rd_we = rd != 0; o.rd = rd; o.rd_val = v; };
        auto w32 = [](uint64_t v) { return uint64_t(sx(v & 0xFFFFFFFFULL, 32)); };
        auto jump = [&](uint64_t t) -> bool {
            if (t & 3) { o.trap = true; o.cause = 0; o.tval = t; return false; }
            o.npc = t;
            return true;
        };

        switch (op) {
            case 0x37: wr(uint64_t(immU)); break;
            case 0x17: wr(pc + uint64_t(immU)); break;
            case 0x6F: if (jump(pc + uint64_t(immJ))) wr(pc + 4); break;
            case 0x67:
                if (f3) return ill();
                if (jump((a + uint64_t(immI)) & ~1ULL)) wr(pc + 4);
                break;
            case 0x63: {
                bool t;
                switch (f3) {
                    case 0: t = a == b; break;
                    case 1: t = a != b; break;
                    case 4: t = int64_t(a) < int64_t(b); break;
                    case 5: t = int64_t(a) >= int64_t(b); break;
                    case 6: t = a < b; break;
                    case 7: t = a >= b; break;
                    default: return ill();
                }
                if (t) jump(pc + uint64_t(immB));
                break;
            }
            case 0x03: {
                if (f3 == 7) return ill();
                unsigned n = 1u << (f3 & 3);
                uint64_t ad = a + uint64_t(immI);
                if (ad & (n - 1)) { o.trap = true; o.cause = 4; o.tval = ad; return o; }
                o.is_load = true; o.maddr = ad; o.msize = n;
                uint64_t v = 0;
                if (mem->in_ram(ad, n)) v = mem->read(ad, n); else o.nondet = true;
                if (!(f3 & 4) && n < 8) v = uint64_t(sx(v, 8 * n));
                wr(v);
                break;
            }
            case 0x23: {
                if (f3 & 4) return ill();
                unsigned n = 1u << f3;
                uint64_t ad = a + uint64_t(immS);
                if (ad & (n - 1)) { o.trap = true; o.cause = 6; o.tval = ad; return o; }
                o.is_store = true; o.maddr = ad; o.msize = n;
                o.mdata = n == 8 ? b : (b & ((1ULL << (8 * n)) - 1));
                break;
            }
            case 0x13: {
                unsigned sh = (in >> 20) & 63;
                switch (f3) {
                    case 0: wr(a + uint64_t(immI)); break;
                    case 2: wr(int64_t(a) < immI); break;
                    case 3: wr(a < uint64_t(immI)); break;
                    case 4: wr(a ^ uint64_t(immI)); break;
                    case 6: wr(a | uint64_t(immI)); break;
                    case 7: wr(a & uint64_t(immI)); break;
                    case 1: if (in >> 26) return ill(); wr(a << sh); break;
                    case 5:
                        if ((in >> 26) == 0) wr(a >> sh);
                        else if ((in >> 26) == 0x10) wr(uint64_t(int64_t(a) >> sh));
                        else return ill();
                        break;
                }
                break;
            }
            case 0x1B: {
                unsigned sh = (in >> 20) & 31;
                switch (f3) {
                    case 0: wr(w32(a + uint64_t(immI))); break;
                    case 1: if (f7) return ill(); wr(w32(uint32_t(a) << sh)); break;
                    case 5:
                        if (f7 == 0) wr(w32(uint32_t(a) >> sh));
                        else if (f7 == 0x20) wr(w32(uint32_t(int32_t(uint32_t(a)) >> sh)));
                        else return ill();
                        break;
                    default: return ill();
                }
                break;
            }
            case 0x33: {
                if (f7 == 1) {
                    __int128 sa = int64_t(a), sb = int64_t(b);
                    unsigned __int128 ua = a, ub = b;
                    switch (f3) {
                        case 0: wr(a * b); break;
                        case 1: wr(uint64_t((sa * sb) >> 64)); break;
                        case 2: wr(uint64_t((sa * __int128(ub)) >> 64)); break;
                        case 3: wr(uint64_t((ua * ub) >> 64)); break;
                        case 4: wr(b == 0 ? ~0ULL : (int64_t(a) == INT64_MIN && int64_t(b) == -1) ? a
                                                   : uint64_t(int64_t(a) / int64_t(b))); break;
                        case 5: wr(b == 0 ? ~0ULL : a / b); break;
                        case 6: wr(b == 0 ? a : (int64_t(a) == INT64_MIN && int64_t(b) == -1) ? 0
                                                 : uint64_t(int64_t(a) % int64_t(b))); break;
                        case 7: wr(b == 0 ? a : a % b); break;
                    }
                } else if (f7 == 0) {
                    switch (f3) {
                        case 0: wr(a + b); break;
                        case 1: wr(a << (b & 63)); break;
                        case 2: wr(int64_t(a) < int64_t(b)); break;
                        case 3: wr(a < b); break;
                        case 4: wr(a ^ b); break;
                        case 5: wr(a >> (b & 63)); break;
                        case 6: wr(a | b); break;
                        case 7: wr(a & b); break;
                    }
                } else if (f7 == 0x20 && f3 == 0) wr(a - b);
                else if (f7 == 0x20 && f3 == 5) wr(uint64_t(int64_t(a) >> (b & 63)));
                else return ill();
                break;
            }
            case 0x3B: {
                int32_t sa = int32_t(uint32_t(a)), sb = int32_t(uint32_t(b));
                uint32_t ua = uint32_t(a), ub = uint32_t(b);
                if (f7 == 1) {
                    switch (f3) {
                        case 0: wr(w32(uint64_t(ua) * ub)); break;
                        case 4: wr(ub == 0 ? ~0ULL : (sa == INT32_MIN && sb == -1) ? w32(uint32_t(sa))
                                                    : w32(uint32_t(sa / sb))); break;
                        case 5: wr(ub == 0 ? ~0ULL : w32(ua / ub)); break;
                        case 6: wr(ub == 0 ? w32(ua) : (sa == INT32_MIN && sb == -1) ? 0
                                                    : w32(uint32_t(sa % sb))); break;
                        case 7: wr(ub == 0 ? w32(ua) : w32(ua % ub)); break;
                        default: return ill();
                    }
                } else if (f7 == 0) {
                    switch (f3) {
                        case 0: wr(w32(ua + ub)); break;
                        case 1: wr(w32(ua << (ub & 31))); break;
                        case 5: wr(w32(ua >> (ub & 31))); break;
                        default: return ill();
                    }
                } else if (f7 == 0x20 && f3 == 0) wr(w32(ua - ub));
                else if (f7 == 0x20 && f3 == 5) wr(w32(uint32_t(sa >> (ub & 31))));
                else return ill();
                break;
            }
            case 0x2F: {   // A extension
                unsigned f5 = in >> 27;
                if (f3 != 2 && f3 != 3) return ill();
                static const bool ok[32] = {1,1,1,1,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0,1,0,0,0};
                if (!ok[f5] || (f5 == 2 && rs2 != 0)) return ill();
                unsigned n = f3 == 2 ? 4 : 8;
                if (a & (n - 1)) { o.trap = true; o.cause = f5 == 2 ? 4 : 6; o.tval = a; return o; }
                o.maddr = a; o.msize = n;
                uint64_t m = n == 8 ? ~0ULL : 0xFFFFFFFFULL;
                auto ext = [&](uint64_t v) { return n == 8 ? v : uint64_t(sx(v, 32)); };
                if (!mem->in_ram(a, n)) { o.nondet = true; o.is_load = true; wr(0); break; }
                uint64_t old = ext(mem->read(a, n));
                if (f5 == 2) { o.is_load = true; wr(old); break; }                 // LR
                if (f5 == 3) { o.is_store = true; o.sc = true; o.nondet = true; o.mdata = b & m; wr(0); break; }
                uint64_t bb = ext(b), nv;
                switch (f5) {
                    case 1:  nv = bb; break;
                    case 0:  nv = old + bb; break;
                    case 4:  nv = old ^ bb; break;
                    case 12: nv = old & bb; break;
                    case 8:  nv = old | bb; break;
                    case 16: nv = int64_t(old) < int64_t(bb) ? old : bb; break;
                    case 20: nv = int64_t(old) < int64_t(bb) ? bb : old; break;
                    case 24: nv = old < bb ? old : bb; break;
                    default: nv = old < bb ? bb : old; break;
                }
                o.is_store = true; o.amo = true; o.mdata = nv & m;
                wr(old);
                break;
            }
            case 0x0B:
                if (f3 || f7) return ill();
                wr(igdc_block_swap64(a, b & 63));
                break;
            case 0x0F:
                if (f3 > 1) return ill();
                break;  // FENCE / FENCE.I
            case 0x73: {
                if (f3 == 0) {
                    if (in == 0x00000073) { o.trap = true; o.cause = 11; o.tval = 0; return o; }
                    if (in == 0x00100073) { o.trap = true; o.cause = 3; o.tval = pc; return o; }
                    if (in == 0x30200073) { o.mret = true; o.npc = mepc; return o; }
                    if (in == 0x10500073) break;  // WFI
                    return ill();
                }
                if (f3 == 4) return ill();
                unsigned ca = in >> 20;
                uint64_t src = (f3 & 4) ? rs1 : a;
                bool w = (f3 & 3) == 1 || rs1 != 0;
                if (!csr_exists(ca) || (w && (ca >> 10) == 3)) return ill();
                uint64_t old = csr_read(ca);
                o.nondet = csr_nondet(ca);
                wr(old);
                if (w) {
                    o.csr_we = true;
                    o.csr_addr = ca;
                    o.csr_val = (f3 & 3) == 1 ? src : (f3 & 3) == 2 ? (old | src) : (old & ~src);
                    o.wrote_minstret = (ca == 0xB02);
                }
                break;
            }
            default: return ill();
        }
        return o;
    }

    // Commit an executed instruction. rd_override supplies nondeterministic values.
    void retire(const Outcome& o, bool use_override, uint64_t rd_override) {
        if (o.rd_we) x[o.rd] = use_override ? rd_override : o.rd_val;
        if (o.csr_we) csr_write(o.csr_addr, o.csr_val);
        if (o.mret) { mie_bit = mpie_bit; mpie_bit = true; }
        if (!o.wrote_minstret) ++minstret;
        pc = o.npc;
    }

    void take_trap(uint64_t cause, uint64_t tval) {
        mepc = pc;
        mcause = cause;
        mtval = tval;
        mpie_bit = mie_bit;
        mie_bit = false;
        uint64_t base = mtvec & ~3ULL;
        pc = ((mtvec & 1) && (cause >> 63)) ? base + 4 * (cause & 0x3F) : base;
    }
};

}  // namespace iss
