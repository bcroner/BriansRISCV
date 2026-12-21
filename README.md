# BriansRISCV
Taking standard RV64GC + RVV 1.0 and pushing the microarchitecture past Apple Silicon (M4/M5-class wide out-of-order superscalar, massive ROB, deep TAGE branch prediction, unified high-bandwidth memory, and tape-out-ready synthesizable SystemVerilog).

## Status

The goal above is the destination. What works today, and is checked on every push:

- **Boots Linux with a standard userspace.** OpenSBI 1.6, Linux 6.12 and a BusyBox shell built against glibc for RV64GC run in simulation; awk computes pi, e and a series in double precision with results identical to an x86 host. 65 million cycles from reset, every retired instruction checked against the reference simulator ([boot log](docs/linux-busybox-boot.log)).
- **SMP Linux on all four harts:** the same kernel brings up 4 CPUs; timer interrupts on every hart, inter-processor interrupts through the CLINT, the UART through the PLIC; 305 million instructions checked across the four harts ([boot log](docs/linux-smp-boot.log)).
- **Core:** superscalar out-of-order RV64IMAFDC (RV64GC) + Zicsr + Zifencei, machine, supervisor and user modes, Sv39 virtual memory, with precise traps and interrupts.
  - 10-wide fetch, decode, rename and retire, with LUI+ADDI macro-op fusion. Fetch parses 16-bit parcels and expands compressed instructions; a 32-bit instruction may cross a page.
  - TAGE branch predictor plus a return-address stack.
  - 384 physical registers and a 640-entry reorder buffer.
  - 64-entry issue queue feeding 6 single-cycle ALU/branch pipes and a multiply/divide unit.
  - Loads, stores, atomics, CSRs and page-table walks are performed in order at the head of the reorder buffer.
  - Trap delegation (medeleg/mideleg) and the supervisor CSR set; 16-entry PMP (OFF, TOR, NA4, NAPOT, lock bits), checked on fetch, data and page-table accesses.
  - Sv39: a 16-entry shared TLB (4 KB, 2 MB and 1 GB pages) with ports for fetch and the ROB head; Svade semantics (software sets A and D); MPRV, SUM and MXR.
  - F and D: an IEEE 754 single/double FPU (`rtl/backend/fpu.sv`) with exact fused multiply-add, iterative divide and square root, all rounding modes and exception flags; FP instructions execute in order at the ROB head.
  - Custom-0 IGDC bit-block swap instruction.
- **Cluster:** 4 cores, each with an 8 KB write-through L1 data cache, kept coherent by store snooping.
  - Atomics (LR/SC and AMOs) performed by the cluster bus as single indivisible transactions.
  - Shared RAM, CLINT timer and software interrupts, a SiFive-compatible PLIC (M and S context per hart), a 16550 UART, and a test finisher.
- **Verification:** every instruction each hart retires is compared against a reference instruction-set simulator (`tb/rv64_iss.hpp`), which has its own Sv39 walker, PMP checker and compressed-instruction expander and does floating point with Berkeley SoftFloat, including on random multi-hart programs.
  - Official riscv-tests, built for RV64IMAFDC: rv64ui, rv64um, rv64ua, rv64uc, rv64uf, rv64ud, rv64mi, rv64si, plus the user-level suites under Sv39 (`-v`): 243 tests.
  - `make fpu-test`: the FPU alone against SoftFloat on random and edge-case operands for every operation and rounding mode.
  - Directed tests in `sw/`: PMP faults and fetch across PMP boundaries, page-crossing instructions, PLIC/UART interrupts to M and S mode.
  - Bare-metal C on all four harts.

Not implemented yet: the V extension, Sv48, hardware A/D updates, debug triggers, misaligned accesses in hardware (they trap; OpenSBI emulates them), an instruction cache, and a real memory controller (RAM is a simulation model). The tape-out workflow has not been run on this design.

## Build and test

Needs Verilator 5, `gcc-riscv64-unknown-elf` and `device-tree-compiler`.

```
make test            # lint, random programs, riscv-tests, C program
make random SEED=7 COUNT=100
make lint VFLAGS="+define+BRV_WIDTH=4 +define+BRV_ROB=64"   # sizes are configurable
```

Run one program: `obj_dir/Vriscv_quad_cluster +elf=prog.elf +verbose`. Tracing: `+traps=N`, `+commits=N`, `+mmio`, `+trace_from=CYCLE`.

## Boot Linux in simulation

Also needs `gcc-riscv64-linux-gnu` with its static glibc (`libc6-dev-riscv64-cross`), `flex`, `bison` and `bc`; the script fetches Linux 6.12, OpenSBI 1.6 and BusyBox 1.36.1.

```
sw/linux/build.sh                 # BusyBox initramfs, kernel (sw/linux/brians_defconfig), OpenSBI fw_payload.bin
make boot-sim                     # 1 hart, 64 MB (BOOT_HARTS, BOOT_RAM_MB); builds obj_boot1/
obj_boot1/Vriscv_quad_cluster +bin=build/linux/fw_payload.bin@0x80000000 +maxcycles=900000000 +verbose \
    '+input_after= # ' '+input=uname -a\ncat /proc/cpuinfo\n'
```

The device tree comes from `dts/make_dts.py` (any number of harts, any RAM size). `+input` types into the UART once `+input_after` has appeared on the console; `+exit_on=TEXT` ends the run when the console prints TEXT. The simulator runs at about 115,000 cycles per second, so the boot to the BusyBox prompt takes about seven minutes. For four harts: `HARTS=4 sw/linux/build.sh`, `make boot-sim BOOT_HARTS=4`, and `obj_boot4/...`; with four harts checked in lockstep the simulator runs about 14,000 cycles per second, so that boot takes about 75 minutes. `MINIMAL=1 sw/linux/build.sh` builds the freestanding `sw/linux/init.c` instead.
