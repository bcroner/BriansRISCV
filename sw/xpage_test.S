# Directed test: 32-bit instructions that cross a 4 KB page boundary.
#
#   x1 at 0x8000_2FFE: upper half in 0x8000_3000 (mapped)
#   x2 at 0x8000_4FFE: upper half in 0x8000_5000 (not mapped in S mode)
#
# M mode (no translation) and S mode (Sv39, 4 KB pages, identity mapped)
# must both run x1 correctly; in S mode x2 must take an instruction page
# fault with mepc = 0x8000_4FFE and mtval = 0x8000_5000 (the faulting half).

    .equ FINISHER, 0x00100000
    .equ L2, 0x80010000
    .equ L1, 0x80011000
    .equ L0, 0x80012000

    .section .text
    .globl _start
_start:
    csrr  t0, mhartid
    bnez  t0, park
    la    t0, trap
    csrw  mtvec, t0
    li    s1, 0                     # set when the expected page fault was seen

    li    t0, -1                    # PMP: everything RWX
    csrw  pmpaddr0, t0
    li    t0, 0x1F
    csrw  pmpcfg0, t0

    li    a0, 0
    jal   ra, x1                    # M mode, physical
    li    t0, 1
    bne   a0, t0, fail

    # page tables: L2[2] -> L1, L1[0] -> L0, L0[0..7] identity except page 5
    li    t0, L2
    li    t1, ((L1 >> 12) << 10) | 1
    sd    t1, 16(t0)
    li    t0, L1
    li    t1, ((L0 >> 12) << 10) | 1
    sd    t1, 0(t0)
    li    t0, L0
    li    t2, 0
1:  li    t3, 5
    beq   t2, t3, 2f
    li    t1, 0x80000
    add   t1, t1, t2
    slli  t1, t1, 10
    ori   t1, t1, 0xCF              # D A X W R V
    slli  t3, t2, 3
    add   t3, t3, t0
    sd    t1, 0(t3)
2:  addi  t2, t2, 1
    li    t3, 8
    blt   t2, t3, 1b

    li    t0, (8 << 60) | (L2 >> 12)
    csrw  satp, t0
    sfence.vma
    li    t0, 0x1800                # MPP = S
    csrc  mstatus, t0
    li    t0, 0x0800
    csrs  mstatus, t0
    la    t0, s_code
    csrw  mepc, t0
    mret

s_code:
    li    a0, 0
    jal   ra, x1                    # S mode, both pages mapped
    li    a1, 1
    li    t0, 1
    bne   a0, t0, s_done
    jal   ra, x2                    # page fault on the upper half
after_x2:
    li    a1, 0
s_done:
    ecall

    .balign 4                       # mtvec needs a 4-byte aligned base
trap:
    csrr  t0, mcause
    li    t1, 12
    beq   t0, t1, pf
    li    t1, 9
    beq   t0, t1, ec
    j     fail
pf:
    csrr  t2, mtval
    li    t3, 0x80005000
    bne   t2, t3, fail
    csrr  t2, mepc
    li    t3, 0x80004FFE
    bne   t2, t3, fail
    li    s1, 1
    la    t4, after_x2
    csrw  mepc, t4
    mret
ec:
    beqz  s1, fail
    bnez  a1, fail
pass:
    li    t0, FINISHER
    li    t1, 0x5555
    sw    t1, 0(t0)
1:  j     1b
fail:
    li    t0, FINISHER
    li    t1, 0x13333
    sw    t1, 0(t0)
1:  j     1b
park:
    wfi
    j     park

    .org 0x2FFE
x1:
    .option push
    .option norvc
    addi  a0, a0, 1                 # 4 bytes, crosses into 0x8000_3000
    .option pop
    ret

    .org 0x4FFE
x2:
    .option push
    .option norvc
    addi  a0, a0, 1                 # crosses into the unmapped page 0x8000_5000
    .option pop
    ret
