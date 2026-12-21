# Changes (21 December 2026): Linux boot

On the `linux-boot` branch, step by step, each checked by the official riscv-tests and the lockstep ISS:

- **A extension.** LR/SC and AMOs are performed by the cluster bus in one transaction; one LR reservation per hart and 64-byte line.
- **Supervisor and user modes.** Full mstatus, the supervisor CSR set, medeleg/mideleg, counter enables, the time CSR, SRET, SFENCE.VMA, privilege checks, delegated traps and supervisor interrupts.
- **Sv39.** Shared TLB, page-table walker at the ROB head, C_IWALK marker for fetch misses, Svade, MPRV/SUM/MXR; satp writes and SFENCE.VMA flush.
- **PMP.** 16 entries enforced on fetch (with a one-instruction fallback where a bundle straddles a region), data and page-table reads; page tables outside RAM raise access faults.
- **C extension.** Parcel-based fetch with an expander, page-crossing 32-bit instructions through a second fetch port and TLB port, IALIGN 16.
- **PLIC and 16550 UART**, a device-tree generator, a 1-hart 64 MB boot simulator, flat-binary loading, console input and exit-on-text in the testbench.
- **Bug found by the boot:** read-modify-writes of mip took SEIP from the PLIC line and latched it into the software SEIP bit, so one UART interrupt became a permanent interrupt storm. RMW of mip now uses only the software bit (regression in `sw/irq_test.S`).
- OpenSBI 1.6 and Linux 6.12 boot to a userspace shell (`sw/linux/`, `docs/linux-boot.log`).
- **F and D extensions** (`rtl/backend/fpu.sv`), checked against Berkeley SoftFloat in the ISS and stand-alone (`make fpu-test`); rv64uf/rv64ud pass.
- **SMP:** the kernel is built with SMP (4 CPUs); with a 4-hart device tree and simulator, Linux brings up all four harts (`docs/linux-smp-boot.log`).
- **Standard userspace:** the kernel now has FPU support and the initramfs holds BusyBox built against glibc for RV64GC; awk's pi, e and series results match an x86 host (`docs/linux-busybox-boot.log`).

# Changes (18 December 2026)

The original RTL did not compile. Even with the compile errors fixed, it could not run a program:

- There was no register file or instruction fetch.
- The ALUs added physical register *numbers* instead of values.
- Rename went straight to execute without waiting for operands.
- Loads used PC+offset as the address and were never connected to the core; stores wrote the PC as data.
- The MOESI "directory" was a single entry indexed as an array.
- The testbench only counted retired slots.

CI also failed: the device tree referenced a `plic` label that did not exist.

The core was rebuilt around the same structure (TAGE, 10-wide decode and rename, 640-entry ROB, wide execute) so that it executes real programs. Everything is now checked instruction by instruction against a reference simulator.

## RTL

- `rtl/pkg/riscv_mclass_pkg.sv`: parameters (overridable with `+define+BRV_WIDTH`, `BRV_ROB`, `BRV_PREGS`, `BRV_IQ`, `BRV_ALU`), uop and writeback types.
- `rtl/frontend/fetch_10wide.sv` (new): PC, fetch buffer, bundle ends at the first control transfer, JAL targets, TAGE for branches, return-address stack.
- `rtl/frontend/tage_predictor.sv`:
  - Indexed by the branch's PC.
  - Folded-history hashes for 4 tagged tables.
  - Trained at retirement.
  - Speculative history restored on flush.
- `rtl/frontend/decode_10wide.sv`: full RV64IM + Zicsr + Zifencei decoder with illegal-instruction detection; LUI+ADDI fusion kept.
- `rtl/backend/rename_10wide.sv`:
  - Real speculative and architectural RATs.
  - Free list with a committed-head pointer, so a flush recovers in one cycle.
- `rtl/backend/issue_queue.sv` (new): busy-table wakeup; selects up to 6 ALU uops and 1 multiply/divide uop per cycle.
- `rtl/backend/phys_regfile.sv` (new): 384 x 64-bit physical registers.
- `rtl/backend/exec_21pipe_engine.sv`:
  - ALU, branch and JAL/JALR resolution, address generation, IGDC swap.
  - Multiplier (3 cycles); restoring divider (64 cycles), with the spec's results for divide-by-zero and overflow.
- `rtl/backend/rob_640.sv`:
  - In-order retirement of up to 10 per cycle.
  - Loads, stores and CSR accesses are performed at the head.
  - Precise exceptions (illegal, misaligned, ecall, ebreak) and interrupts (timer, software).
  - MRET, FENCE.I, and the machine-mode CSRs (mstatus, misa, mie, mtvec, mscratch, mepc, mcause, mtval, mip, mcycle, minstret, mhartid, etc.).
- `rtl/mem/l1d_cache.sv` (new): 8 KB write-through L1D with snooped write-update coherence; MMIO is uncached.
- `rtl/soc/riscv_soc_tile.sv`, `rtl/soc/riscv_quad_cluster.sv`: 4 tiles, a round-robin bus, RAM model, CLINT, UART, finisher and riscv-tests `tohost`.
- Removed `rtl/mem/l1d_nonblocking_prefetch.sv`, `mmu_sv48_tlb.sv` and `unified_l2_l3_mem.sv`. They were never exercised and can't be used until there is an S-mode and an external memory interface.

## Verification

- `tb/rv64_iss.hpp`: reference ISS for exactly the implemented architecture.
- `tb/brv_harness.hpp`: lockstep harness. The RTL reports each retired instruction and trap over DPI. The harness checks pc, instruction, rd value, memory address, store data, trap cause/tval and interrupt enables against the ISS, in the RTL's global store order.
- `tb/rvgen.hpp`: random multi-hart programs. They cover branches, jumps, calls and returns, loops, loads and stores to private and shared memory, CSRs, traps, timer and cross-hart interrupts, and MMIO.
- `sw/`: bare-metal C startup and a 4-hart prime count with timer interrupts.
- `Makefile`, `.github/workflows/ci.yml`: lint, random programs, riscv-tests, C program, device tree, firmware.

Results on 18 December 2026:

- Lint: clean with `-Wall`.
- riscv-tests: 82 of 85 pass, all instruction-matched. The 3 skipped need optional features (debug triggers, PMP, hardware misaligned access).
- Random programs: 4 harts, all passing, in the full-size and 5 other configurations (1- to 16-wide, tiny and large ROB, issue queue and register file).
- A planted SUBW bug is caught within 200 cycles.

## Other files

- `dts/brians_riscv_quad.dts`: fixed the missing `plic` reference (the SoC has no PLIC; that node was removed). The ISA string, memory size and caches now describe the actual hardware.
- `firmware/opensbi_brians_platform.c`: removed `sfence.vma`, which is illegal on a machine-mode-only core.
- `asic/config.json`: file list updated.
