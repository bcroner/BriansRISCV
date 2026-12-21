# BriansRISCV
Taking standard RV64GC + RVV 1.0 and pushing the microarchitecture past Apple Silicon (M4/M5-class wide out-of-order superscalar, massive ROB, deep TAGE branch prediction, unified high-bandwidth memory, and tape-out-ready synthesizable SystemVerilog).

## Status

The goal above is the destination. What works today, and is checked on every push:

- **Boots Linux.** OpenSBI 1.6 and Linux 6.12 boot to a userspace shell in simulation, in about 28 million cycles, with every retired instruction checked against the reference simulator ([boot log](docs/linux-boot.log)).
- **Core:** superscalar out-of-order RV64IMAC + Zicsr + Zifencei, machine, supervisor and user modes, Sv39 virtual memory, with precise traps and interrupts.
  - 10-wide fetch, decode, rename and retire, with LUI+ADDI macro-op fusion. Fetch parses 16-bit parcels and expands compressed instructions; a 32-bit instruction may cross a page.
  - TAGE branch predictor plus a return-address stack.
  - 384 physical registers and a 640-entry reorder buffer.
  - 64-entry issue queue feeding 6 single-cycle ALU/branch pipes and a multiply/divide unit.
  - Loads, stores, atomics, CSRs and page-table walks are performed in order at the head of the reorder buffer.
  - Trap delegation (medeleg/mideleg) and the supervisor CSR set; 16-entry PMP (OFF, TOR, NA4, NAPOT, lock bits), checked on fetch, data and page-table accesses.
  - Sv39: a 16-entry shared TLB (4 KB, 2 MB and 1 GB pages) with ports for fetch and the ROB head; Svade semantics (software sets A and D); MPRV, SUM and MXR.
  - Custom-0 IGDC bit-block swap instruction.
- **Cluster:** 4 cores, each with an 8 KB write-through L1 data cache, kept coherent by store snooping.
  - Atomics (LR/SC and AMOs) performed by the cluster bus as single indivisible transactions.
  - Shared RAM, CLINT timer and software interrupts, a SiFive-compatible PLIC (M and S context per hart), a 16550 UART, and a test finisher.
- **Verification:** every instruction each hart retires is compared against a reference instruction-set simulator (`tb/rv64_iss.hpp`), which has its own Sv39 walker, PMP checker and compressed-instruction expander, including on random multi-hart programs.
  - Official riscv-tests, built with compressed instructions: rv64ui, rv64um, rv64ua, rv64uc, rv64mi, rv64si, plus rv64ui/um/ua/uc under Sv39 in user mode (`-v`): 197 tests.
  - Directed tests in `sw/`: PMP faults and fetch across PMP boundaries, page-crossing instructions, PLIC/UART interrupts to M and S mode.
  - Bare-metal C on all four harts.

Not implemented yet: the F, D and V extensions (so standard RV64GC distro userspace cannot run yet: the boot uses a freestanding `/init`), Sv48, hardware A/D updates, debug triggers, misaligned accesses in hardware (they trap; OpenSBI emulates them), an instruction cache, and a real memory controller (RAM is a simulation model). The tape-out workflow has not been run on this design.

## Build and test

Needs Verilator 5, `gcc-riscv64-unknown-elf` and `device-tree-compiler`.

```
make test            # lint, random programs, riscv-tests, C program
make random SEED=7 COUNT=100
make lint VFLAGS="+define+BRV_WIDTH=4 +define+BRV_ROB=64"   # sizes are configurable
```

Run one program: `obj_dir/Vriscv_quad_cluster +elf=prog.elf +verbose`. Tracing: `+traps=N`, `+commits=N`, `+mmio`, `+trace_from=CYCLE`.

## Boot Linux in simulation

Also needs `gcc-riscv64-linux-gnu`, `flex`, `bison` and `bc`; the script fetches Linux 6.12 and OpenSBI 1.6.

```
sw/linux/build.sh                 # /init, kernel (sw/linux/brians_defconfig), OpenSBI fw_payload.bin
make boot-sim                     # 1 hart, 64 MB (BOOT_HARTS, BOOT_RAM_MB)
obj_boot/Vriscv_quad_cluster +bin=build/linux/fw_payload.bin@0x80000000 +maxcycles=600000000 +verbose \
    '+input_after=brians# ' '+input=uname\ncpuinfo\n'
```

The device tree comes from `dts/make_dts.py` (any number of harts, any RAM size). `+input` types into the UART once `+input_after` has appeared on the console; `+exit_on=TEXT` ends the run when the console prints TEXT. The simulator runs at about 115,000 cycles per second, so the boot takes four to five minutes.
