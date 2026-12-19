# BriansRISCV
Taking standard RV64GC + RVV 1.0 and pushing the microarchitecture past Apple Silicon (M4/M5-class wide out-of-order superscalar, massive ROB, deep TAGE branch prediction, unified high-bandwidth memory, and tape-out-ready synthesizable SystemVerilog).

## Status

The goal above is the destination. What works today, and is checked on every push:

- **Core:** superscalar out-of-order RV64IM + Zicsr + Zifencei, machine mode, with precise traps and interrupts.
  - 10-wide fetch, decode, rename and retire, with LUI+ADDI macro-op fusion.
  - TAGE branch predictor plus a return-address stack.
  - 384 physical registers and a 640-entry reorder buffer.
  - 64-entry issue queue feeding 6 single-cycle ALU/branch pipes and a multiply/divide unit.
  - Custom-0 IGDC bit-block swap instruction.
- **Cluster:** 4 cores, each with an 8 KB write-through L1 data cache, kept coherent by store snooping.
  - Shared RAM, CLINT timer and software interrupts, UART, and a test finisher.
- **Verification:** every instruction each hart retires is compared against a reference instruction-set simulator (`tb/rv64_iss.hpp`), including on random multi-hart programs.
  - Official riscv-tests: rv64ui, rv64um and rv64mi.
  - Bare-metal C on all four harts.

Not implemented yet: the C, A, F, D and V extensions, supervisor and user modes, Sv48 virtual memory (so Linux and OpenSBI cannot boot yet), PMP, debug triggers, misaligned accesses in hardware (they trap), an instruction cache, and a real memory controller (RAM is a simulation model). The tape-out workflow has not been run on this design.

## Build and test

Needs Verilator 5, `gcc-riscv64-unknown-elf` and `device-tree-compiler`.

```
make test            # lint, random programs, riscv-tests, C program
make random SEED=7 COUNT=100
make lint VFLAGS="+define+BRV_WIDTH=4 +define+BRV_ROB=64"   # sizes are configurable
```

Run one program: `obj_dir/Vriscv_quad_cluster +elf=prog.elf +verbose`.
