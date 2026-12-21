// Reference instruction-set simulator for the BriansRISCV verification harness.
//
// Implements exactly the architecture the RTL claims: RV64IMA + Zicsr +
// Zifencei, machine, supervisor and user modes with trap delegation, the custom-0 IGDC bit-block swap, precise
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
    uint64_t paddr = 0;           // physical address of a load/store/AMO
    uint32_t inst = 0;            // the instruction fetched at pc
    unsigned msize = 0;
    uint64_t npc = 0;
    bool wrote_minstret = false;
    // deferred side effects
    bool csr_we = false;
    unsigned csr_addr = 0;
    uint64_t csr_val = 0;
    bool mret = false, sret = false;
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
    unsigned priv = 3;           // 0 U, 1 S, 3 M
    bool mie_bit = false, mpie_bit = false, sie_bit = false, spie_bit = false, spp = false;
    bool mprv = false, sum = false, mxr = false, tvm = false, tw = false, tsr = false;
    unsigned mpp = 3;
    uint64_t mie = 0, mtvec = 0, mscratch = 0, mepc = 0, mcause = 0, mtval = 0, minstret = 0;
    uint64_t stvec = 0, sscratch = 0, sepc = 0, scause = 0, stval = 0, satp = 0;
    uint64_t medeleg = 0, mideleg = 0, mip_sw = 0;
    uint32_t mcounteren = 0, scounteren = 0;
    bool menvcfg = false, senvcfg = false;
    uint64_t pmpcfg0 = 0, pmpcfg2 = 0, pmpaddr[16] = {0};
    uint64_t mcycle_shadow = 0;  // last value seen from the RTL

    static constexpr uint64_t MISA = (2ULL << 62) | (1ULL << 0) | (1ULL << 8) | (1ULL << 12) |
                                     (1ULL << 18) | (1ULL << 20);
    static constexpr uint64_t SSTATUS_MASK = 0x00000003000C0122ULL;

    uint64_t mstatus() const {
        return (2ULL << 34) | (2ULL << 32) | (uint64_t(tsr) << 22) | (uint64_t(tw) << 21) |
               (uint64_t(tvm) << 20) | (uint64_t(mxr) << 19) | (uint64_t(sum) << 18) | (uint64_t(mprv) << 17) |
               (uint64_t(mpp) << 11) | (uint64_t(spp) << 8) | (uint64_t(mpie_bit) << 7) | (uint64_t(spie_bit) << 5) |
               (uint64_t(mie_bit) << 3) | (uint64_t(sie_bit) << 1);
    }

    // ---------------- Sv39 ----------------
    enum Acc { FETCH = 0, LOAD = 1, STORE = 2 };

    // PTE flags {D,A,G,U,X,W,R,V}; Svade: hardware never sets A or D.
    bool pte_allows(uint64_t f, int acc, unsigned ep) const {
        if (!((f >> 6) & 1)) return false;
        if (acc == STORE && !((f >> 7) & 1)) return false;
        bool u = (f >> 4) & 1;
        if (ep == 0 && !u) return false;
        if (ep == 1 && u && (acc == FETCH || !sum)) return false;
        if (acc == FETCH) return (f >> 3) & 1;
        if (acc == LOAD) return ((f >> 1) & 1) || (mxr && ((f >> 3) & 1));
        return (f >> 2) & 1;
    }

    // ---------------- PMP ----------------
    uint8_t pmp_cfg(unsigned i) const { return uint8_t((i < 8 ? pmpcfg0 : pmpcfg2) >> (8 * (i & 7))); }

    bool pmp_ok(uint64_t pa, uint64_t len, int acc, unsigned ep) const {
        uint64_t end = pa + len;
        for (unsigned i = 0; i < 16; ++i) {
            uint8_t c = pmp_cfg(i);
            unsigned a = (c >> 3) & 3;
            if (!a) continue;
            uint64_t lo, hi, ad = pmpaddr[i];
            if (a == 1) { lo = i ? pmpaddr[i - 1] << 2 : 0; hi = ad << 2; }
            else if (a == 2) { lo = ad << 2; hi = lo + 4; }
            else { uint64_t m = ad ^ (ad + 1); lo = (ad & ~m) << 2; hi = ((ad & ~m) + m + 1) << 2; }
            if (!(pa < hi && end > lo)) continue;
            if (pa < lo || end > hi) return false;                  // partial match
            if (ep == 3 && !(c & 0x80)) return true;
            return acc == FETCH ? (c >> 2) & 1 : acc == LOAD ? c & 1 : (c >> 1) & 1;
        }
        return ep == 3;
    }

    enum Xlat { XL_OK, XL_PAGE, XL_ACCESS };

    // Translate va for an access and check PMP on the result.
    Xlat translate(uint64_t va, int acc, uint64_t& pa, unsigned len) const {
        unsigned ep = (acc != FETCH && mprv && priv == 3) ? mpp : priv;
        Xlat x = walk(va, acc, ep, pa);
        if (x != XL_OK) return x;
        return pmp_ok(pa, len, acc, ep) ? XL_OK : XL_ACCESS;
    }

    Xlat walk(uint64_t va, int acc, unsigned ep, uint64_t& pa) const {
        if (ep == 3 || (satp >> 60) != 8) { pa = va; return XL_OK; }
        if (uint64_t(int64_t(va << 25) >> 25) != va) return XL_PAGE;
        const uint64_t PPN = (1ULL << 44) - 1;
        uint64_t a = (satp & PPN) << 12;
        for (int lvl = 2; lvl >= 0; --lvl) {
            uint64_t pa_pte = a + ((va >> (12 + 9 * lvl)) & 511) * 8;
            // page tables must be in RAM; their reads are checked by PMP as S-mode loads
            if (!mem->in_ram(pa_pte, 8) || !pmp_ok(pa_pte, 8, LOAD, 1)) return XL_ACCESS;
            uint64_t pte = mem->read(pa_pte, 8);
            bool v = pte & 1, r = (pte >> 1) & 1, w = (pte >> 2) & 1, x = (pte >> 3) & 1;
            if (!v || (!r && w) || (pte >> 54)) return XL_PAGE;
            uint64_t ppn = (pte >> 10) & PPN;
            if (r || x) {
                if (lvl > 0 && (ppn & ((1ULL << (9 * lvl)) - 1))) return XL_PAGE;   // misaligned superpage
                if (!pte_allows(pte & 0xFF, acc, ep)) return XL_PAGE;
                uint64_t m = (1ULL << (12 + 9 * lvl)) - 1;
                pa = ((ppn << 12) & ~m) | (va & m);
                return XL_OK;
            }
            if (lvl == 0 || (pte & 0xD0)) return XL_PAGE;   // D, A or U set on a non-leaf
            a = ppn << 12;
        }
        return XL_PAGE;
    }

    // Fetch (with translation) and execute the instruction at pc.
    Outcome step() const {
        uint64_t pa;
        Xlat x = translate(pc, FETCH, pa, 4);
        if (x != XL_OK) {
            Outcome o; o.trap = true; o.cause = x == XL_PAGE ? 12 : 1; o.tval = pc; o.npc = pc + 4;
            return o;
        }
        uint32_t in = mem->in_ram(pa, 4) ? uint32_t(mem->read(pa, 4)) : 0;
        Outcome o = execute(in);
        o.inst = in;
        return o;
    }

    static bool csr_exists(unsigned a) {
        switch (a) {
            case 0x300: case 0x301: case 0x302: case 0x303: case 0x304: case 0x305: case 0x306: case 0x30A:
            case 0x340: case 0x341: case 0x342: case 0x343: case 0x344:
            case 0x100: case 0x104: case 0x105: case 0x106: case 0x10A:
            case 0x140: case 0x141: case 0x142: case 0x143: case 0x144: case 0x180:
            case 0x3A0: case 0x3A2:
            case 0xB00: case 0xB02: case 0xC00: case 0xC01: case 0xC02:
            case 0xF11: case 0xF12: case 0xF13: case 0xF14: case 0xF15: return true;
            default: break;
        }
        return (a >= 0xB03 && a <= 0xB1F) || (a >= 0xC03 && a <= 0xC1F) || (a >= 0x323 && a <= 0x33F) ||
               (a >= 0x3B0 && a <= 0x3BF);
    }
    static bool csr_nondet(unsigned a) {
        return a == 0xB00 || a == 0xC00 || a == 0xC01 || a == 0x344 || a == 0x144;
    }
    bool csr_ok(unsigned a, bool w) const {
        if (!csr_exists(a)) return false;
        if (priv < ((a >> 8) & 3)) return false;
        if (w && (a >> 10) == 3) return false;
        if (a == 0x180 && priv == 1 && tvm) return false;
        if (a >= 0xC00 && a <= 0xC1F) {
            if (priv != 3 && !((mcounteren >> (a & 31)) & 1)) return false;
            if (priv == 0 && !((scounteren >> (a & 31)) & 1)) return false;
        }
        return true;
    }
    // Would the RTL be allowed to take interrupt `code` now?
    bool irq_enabled(unsigned code) const {
        if (!((mie >> code) & 1)) return false;
        if ((mideleg >> code) & 1) return priv == 0 || (priv == 1 && sie_bit);
        return priv != 3 || mie_bit;
    }

    uint64_t csr_read(unsigned a) const {
        switch (a) {
            case 0x300: return mstatus();
            case 0x301: return MISA;
            case 0x302: return medeleg;
            case 0x303: return mideleg;
            case 0x304: return mie;
            case 0x305: return mtvec;
            case 0x306: return mcounteren;
            case 0x30A: return menvcfg;
            case 0x340: return mscratch;
            case 0x341: return mepc;
            case 0x342: return mcause;
            case 0x343: return mtval;
            case 0x344: return mip_sw;                 // external bits come from the RTL
            case 0x100: return mstatus() & SSTATUS_MASK;
            case 0x104: return mie & mideleg;
            case 0x105: return stvec;
            case 0x106: return scounteren;
            case 0x10A: return senvcfg;
            case 0x140: return sscratch;
            case 0x141: return sepc;
            case 0x142: return scause;
            case 0x143: return stval;
            case 0x144: return mip_sw & mideleg;
            case 0x180: return satp;
            case 0x3A0: return pmpcfg0;
            case 0x3A2: return pmpcfg2;
            case 0xB00: case 0xC00: return mcycle_shadow;
            case 0xB02: case 0xC02: return minstret;
            case 0xF14: return hartid;
            default: return (a >= 0x3B0 && a <= 0x3BF) ? pmpaddr[a & 15] : 0;
        }
    }

    void csr_write(unsigned a, uint64_t v) {
        switch (a) {
            case 0x300: {
                sie_bit = (v >> 1) & 1; mie_bit = (v >> 3) & 1; spie_bit = (v >> 5) & 1; mpie_bit = (v >> 7) & 1;
                spp = (v >> 8) & 1;
                unsigned m = (v >> 11) & 3; mpp = m == 2 ? 0 : m;
                mprv = (v >> 17) & 1; sum = (v >> 18) & 1; mxr = (v >> 19) & 1;
                tvm = (v >> 20) & 1; tw = (v >> 21) & 1; tsr = (v >> 22) & 1;
                break;
            }
            case 0x100:
                sie_bit = (v >> 1) & 1; spie_bit = (v >> 5) & 1; spp = (v >> 8) & 1;
                sum = (v >> 18) & 1; mxr = (v >> 19) & 1;
                break;
            case 0x302: medeleg = v & 0xB3FF; break;
            case 0x303: mideleg = v & 0x222; break;
            case 0x304: mie = v & 0xAAA; break;
            case 0x104: mie = (mie & ~mideleg) | (v & mideleg); break;
            case 0x305: mtvec = (v & ~3ULL) | (v & 1); break;
            case 0x105: stvec = (v & ~3ULL) | (v & 1); break;
            case 0x306: mcounteren = uint32_t(v); break;
            case 0x106: scounteren = uint32_t(v); break;
            case 0x30A: menvcfg = v & 1; break;
            case 0x10A: senvcfg = v & 1; break;
            case 0x340: mscratch = v; break;
            case 0x341: mepc = v & ~3ULL; break;
            case 0x342: mcause = v; break;
            case 0x343: mtval = v; break;
            case 0x344: mip_sw = v & 0x222; break;
            case 0x140: sscratch = v; break;
            case 0x141: sepc = v & ~3ULL; break;
            case 0x142: scause = v; break;
            case 0x143: stval = v; break;
            case 0x144: mip_sw = (mip_sw & ~(mideleg & 2)) | (v & mideleg & 2); break;
            case 0x180:
                if ((v >> 60) == 0 || (v >> 60) == 8) satp = (v & (0xFULL << 60)) | (v & ((1ULL << 44) - 1));
                break;
            case 0x3A0: case 0x3A2: {
                uint64_t& r = a == 0x3A0 ? pmpcfg0 : pmpcfg2;
                for (unsigned k = 0; k < 8; ++k)
                    if (!((r >> (8 * k + 7)) & 1)) r = (r & ~(0xFFULL << (8 * k))) | (v & (0xFFULL << (8 * k)));
                break;
            }
            case 0xB02: minstret = v; break;
            default:
                if (a >= 0x3B0 && a <= 0x3BF) {
                    unsigned i = a & 15;
                    uint8_t nxt = i < 15 ? pmp_cfg(i + 1) : 0;
                    if (!(pmp_cfg(i) & 0x80) && !((nxt & 0x80) && ((nxt >> 3) & 3) == 1))
                        pmpaddr[i] = v & ((1ULL << 54) - 1);
                }
                break;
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
                uint64_t pa;
                if (Xlat x = translate(ad, LOAD, pa, n); x != XL_OK) {
                    o.trap = true; o.cause = x == XL_PAGE ? 13 : 5; o.tval = ad; return o;
                }
                o.is_load = true; o.maddr = ad; o.paddr = pa; o.msize = n;
                uint64_t v = 0;
                if (mem->in_ram(pa, n)) v = mem->read(pa, n); else o.nondet = true;
                if (!(f3 & 4) && n < 8) v = uint64_t(sx(v, 8 * n));
                wr(v);
                break;
            }
            case 0x23: {
                if (f3 & 4) return ill();
                unsigned n = 1u << f3;
                uint64_t ad = a + uint64_t(immS);
                if (ad & (n - 1)) { o.trap = true; o.cause = 6; o.tval = ad; return o; }
                uint64_t pa;
                if (Xlat x = translate(ad, STORE, pa, n); x != XL_OK) {
                    o.trap = true; o.cause = x == XL_PAGE ? 15 : 7; o.tval = ad; return o;
                }
                o.is_store = true; o.maddr = ad; o.paddr = pa; o.msize = n;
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
                uint64_t pa;
                if (Xlat x = translate(a, f5 == 2 ? LOAD : STORE, pa, n); x != XL_OK) {
                    o.trap = true; o.tval = a;
                    o.cause = x == XL_PAGE ? (f5 == 2 ? 13 : 15) : (f5 == 2 ? 5 : 7);
                    return o;
                }
                o.maddr = a; o.paddr = pa; o.msize = n;
                uint64_t m = n == 8 ? ~0ULL : 0xFFFFFFFFULL;
                auto ext = [&](uint64_t v) { return n == 8 ? v : uint64_t(sx(v, 32)); };
                if (!mem->in_ram(pa, n)) { o.nondet = true; o.is_load = true; wr(0); break; }
                uint64_t old = ext(mem->read(pa, n));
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
                    if (f7 == 0x09 && rd == 0) {                           // SFENCE.VMA
                        if (priv == 0 || (priv == 1 && tvm)) return ill();
                        break;
                    }
                    if (in == 0x00000073) { o.trap = true; o.cause = 8 + priv; o.tval = 0; return o; }
                    if (in == 0x00100073) { o.trap = true; o.cause = 3; o.tval = pc; return o; }
                    if (in == 0x30200073) {
                        if (priv != 3) return ill();
                        o.mret = true; o.npc = mepc; return o;
                    }
                    if (in == 0x10200073) {
                        if (priv == 0 || (priv == 1 && tsr)) return ill();
                        o.sret = true; o.npc = sepc; return o;
                    }
                    if (in == 0x10500073) {                                 // WFI
                        if (priv == 0 || (priv == 1 && tw)) return ill();
                        break;
                    }
                    return ill();
                }
                if (f3 == 4) return ill();
                unsigned ca = in >> 20;
                uint64_t src = (f3 & 4) ? rs1 : a;
                bool w = (f3 & 3) == 1 || rs1 != 0;
                if (!csr_ok(ca, w)) return ill();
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
        if (o.mret) {
            priv = mpp; mie_bit = mpie_bit; mpie_bit = true;
            if (mpp != 3) mprv = false;
            mpp = 0;
        }
        if (o.sret) {
            priv = spp ? 1 : 0; sie_bit = spie_bit; spie_bit = true; spp = false; mprv = false;
        }
        if (!o.wrote_minstret) ++minstret;
        pc = o.npc;
    }

    void take_trap(uint64_t cause, uint64_t tval) {
        bool irq = cause >> 63;
        unsigned code = unsigned(cause & 63);
        bool to_s = irq ? ((mideleg >> code) & 1) : (priv != 3 && ((medeleg >> code) & 1));
        uint64_t tvec;
        if (to_s) {
            sepc = pc; scause = cause; stval = tval;
            spp = priv == 1; spie_bit = sie_bit; sie_bit = false; priv = 1;
            tvec = stvec;
        } else {
            mepc = pc; mcause = cause; mtval = tval;
            mpp = priv; mpie_bit = mie_bit; mie_bit = false; priv = 3;
            tvec = mtvec;
        }
        uint64_t base = tvec & ~3ULL;
        pc = ((tvec & 1) && irq) ? base + 4 * code : base;
    }
};

}  // namespace iss
