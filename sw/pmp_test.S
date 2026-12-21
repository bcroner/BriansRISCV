# Directed test for PMP enforcement and page-table access faults.
#
# Hart 0 sets up PMP regions, then runs a sequence of accesses in M and S
# mode. Each one is expected to trap with a given mcause and mtval; the trap
# handler checks both against a table, then resumes at the next step. The
# test passes through the finisher when the last expected trap has been seen.
#
#   0x8001_0000  32 B  R-X       straight-line code that falls through into...
#   0x8001_0020  32 B  R--       ...code that must not run (fetch bundles that
#                                straddle the two are fetched one word at a time)
#   0x8000_0000  1 MB  RWX       code and data (lower priority than the above)
#   0x8010_0000  4 KB  R         read-only page
#   0x8010_1000  4 KB  ---       no access from S/U (M unlocked: allowed)
#   0x8010_3000  4 KB  --- L     locked: no access even from M
#   0x0000_0000  2 GB  RW        devices (CLINT, UART, finisher)

    .equ FINISHER, 0x00100000
    .equ NAPOT, 0x18

    .section .text
    .globl _start
_start:
    csrr  t0, mhartid
    bnez  t0, park
    la    t0, trap
    csrw  mtvec, t0

    li    t0, (0x80010000 >> 2) | (32 / 8 - 1)
    csrw  pmpaddr0, t0
    li    t0, (0x80010020 >> 2) | (32 / 8 - 1)
    csrw  pmpaddr1, t0
    li    t0, (0x80000000 >> 2) | (0x100000 / 8 - 1)
    csrw  pmpaddr2, t0
    li    t0, (0x80100000 >> 2) | (0x1000 / 8 - 1)
    csrw  pmpaddr3, t0
    li    t0, (0x80101000 >> 2) | (0x1000 / 8 - 1)
    csrw  pmpaddr4, t0
    li    t0, (0x80000000 / 8 - 1)
    csrw  pmpaddr5, t0
    li    t0, (0x80103000 >> 2) | (0x1000 / 8 - 1)
    csrw  pmpaddr6, t0
    li    t0, (NAPOT | 5) | ((NAPOT | 1) << 8) | ((NAPOT | 7) << 16) | ((NAPOT | 1) << 24) | (NAPOT << 32) | ((NAPOT | 3) << 40) | ((0x80 | NAPOT) << 48)
    csrw  pmpcfg0, t0

    # ---- M mode
    li    a0, 0x80101000
    ld    a1, 0(a0)                 # allowed: M mode and the entry is not locked
    li    a0, 0x80103000
    ld    a1, 0(a0)                 # trap 0: load access fault (locked entry)
m_after:
    csrr  t1, pmpaddr6              # locked: writes are ignored
    csrw  pmpaddr6, zero
    csrr  t2, pmpaddr6
    bne   t1, t2, fail
    li    t0, 0x1800                # MPP = S
    csrc  mstatus, t0
    li    t0, 0x0800
    csrs  mstatus, t0
    la    t0, s_start
    csrw  mepc, t0
    mret

    # ---- S mode
s_start:
    li    a0, 0x80100000
    ld    a1, 0(a0)                 # allowed: read-only page
    sd    a1, 0(a0)                 # trap 1: store access fault
s1:
    li    a0, 0x80101000
    ld    a1, 0(a0)                 # trap 2: load access fault
s2:
    li    a0, 0x80101000
    jr    a0                        # trap 3: instruction access fault at 0x80101000
s3:
    li    t0, (8 << 60) | (0x10000000 >> 12)
    csrw  satp, t0                  # root page table outside RAM
s3_next:
    nop                             # trap 4: fetching it walks a PTE outside RAM
s4:
    li    a0, 0
    li    t0, 0x80010000
    jr    t0                        # trap 5: falls off the end of the R-X region
x_check:
    li    t0, 7                     # exactly the 7 instructions before the boundary ran
    bne   a0, t0, fail
    ecall                           # trap 6: ecall from S, ends the test

    # ---- trap handler: check mcause and mtval, resume at the next step
    .balign 4                       # mtvec needs a 4-byte aligned base
trap:
    la    t0, stage
    ld    t1, 0(t0)
    la    t2, table
    slli  t3, t1, 5
    add   t2, t2, t3
    ld    t4, 0(t2)
    csrr  t5, mcause
    bne   t4, t5, fail
    ld    t4, 8(t2)
    csrr  t5, mtval
    bne   t4, t5, fail
    csrw  satp, zero
    ld    t4, 16(t2)
    csrw  mepc, t4
    addi  t1, t1, 1
    sd    t1, 0(t0)
    mret

pass:
    li    t0, FINISHER
    li    t1, 0x5555
    sw    t1, 0(t0)
1:  j     1b

fail:
    la    t0, stage
    ld    t1, 0(t0)
    addi  t1, t1, 1
    slli  t1, t1, 16
    li    t2, 0x3333
    or    t1, t1, t2
    li    t0, FINISHER
    sw    t1, 0(t0)
1:  j     1b

park:
    wfi
    j     park

    .balign 0x10000                 # 0x8001_0000
    .option push
    .option norvc                   # 32-bit instructions, so the boundary is at a known slot
xcode:
    .rept 7
    addi  a0, a0, 1
    .endr
    nop
xdenied:                            # 0x8001_0020: readable, not executable
    .rept 8
    addi  a0, a0, 100
    .endr
    .option pop

    .section .data
    .balign 8
stage:
    .dword 0
table:          # mcause, mtval, resume pc, unused
    .dword 5,  0x80103000, m_after, 0
    .dword 7,  0x80100000, s1, 0
    .dword 5,  0x80101000, s2, 0
    .dword 1,  0x80101000, s3, 0
    .dword 1,  s3_next, s4, 0
    .dword 1,  xdenied, x_check, 0
    .dword 9,  0, pass, 0
