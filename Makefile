# BriansRISCV build and verification.
#   make lint      Verilator lint, all warnings
#   make build     cluster simulator with lockstep checking (obj_dir/Vriscv_quad_cluster)
#   make random    random programs on all four harts, checked against the reference ISS
#   make isa       official riscv-tests: physical (-p) rv64ui/um/ua/mi/si and
#                  virtual-memory (-v, Sv39, user mode) rv64ui/um/ua
#   make sw        bare-metal C programs in sw/
#   make test      all of the above
#   make dtb fw    device tree and firmware objects

RTL := rtl/pkg/riscv_mclass_pkg.sv \
       rtl/frontend/tage_predictor.sv rtl/frontend/fetch_10wide.sv rtl/frontend/decode_10wide.sv \
       rtl/backend/rename_10wide.sv rtl/backend/issue_queue.sv rtl/backend/phys_regfile.sv \
       rtl/backend/exec_21pipe_engine.sv rtl/backend/fpu.sv rtl/backend/rob_640.sv \
       rtl/core/riscv_mclass_top.sv rtl/mem/l1d_cache.sv rtl/mem/tlb_sv39.sv rtl/mem/pmp_check.sv \
       rtl/soc/riscv_soc_tile.sv rtl/soc/uart16550.sv rtl/soc/plic.sv rtl/soc/riscv_quad_cluster.sv

VFLAGS  ?=
JOBS    ?= 0
SEED    ?= 1
COUNT   ?= 20
ITEMS   ?= 400
RVGCC   ?= riscv64-unknown-elf-gcc
RVFLAGS := -march=rv64imafdc_zicsr_zifencei -mabi=lp64 -mcmodel=medany -static -nostdlib -nostartfiles
RVTESTS_COMMIT := d11abcf43810c3f3abcb3e033d4b7de165cd07e7
# optional features this core does not implement: debug triggers, misaligned access in hardware
ISA_SKIP := rv64mi-p-breakpoint rv64ui-p-ma_data rv64ui-v-ma_data

SIM := obj_dir/Vriscv_quad_cluster

# Berkeley SoftFloat 3 with RISC-V NaN rules, for the reference simulator's F/D
SOFTFLOAT_COMMIT := c7108fe
SOFTFLOAT := build/softfloat/build/Linux-x86_64-GCC/softfloat.a
SF_INC    := $(CURDIR)/build/softfloat/source/include

$(SOFTFLOAT):
	rm -rf build/softfloat
	git clone https://github.com/ucb-bar/berkeley-softfloat-3 build/softfloat
	cd build/softfloat && git checkout -q $(SOFTFLOAT_COMMIT)
	$(MAKE) -C build/softfloat/build/Linux-x86_64-GCC SPECIALIZE_TYPE=RISCV

.PHONY: lint build random isa sw test dtb fw clean boot-sim fpu-test

# Simulator for booting OpenSBI / Linux: BOOT_HARTS harts, BOOT_RAM_MB of RAM.
BOOT_HARTS  ?= 1
BOOT_RAM_MB ?= 64
BOOT_DIR    := obj_boot$(BOOT_HARTS)
BOOT_SIM    := $(BOOT_DIR)/Vriscv_quad_cluster

$(BOOT_SIM): $(RTL) tb/*.cpp tb/*.hpp $(SOFTFLOAT)
	verilator -O3 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style --Mdir $(BOOT_DIR) \
	  +define+BRV_TRACE +define+BRV_NUM_CORES=$(BOOT_HARTS) +define+BRV_RAM_MB=$(BOOT_RAM_MB) $(VFLAGS) \
	  --top-module riscv_quad_cluster $(RTL) tb/tb_quad_cluster.cpp \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb -I$(SF_INC) -DBRV_NUM_CORES=$(BOOT_HARTS) -DBRV_RAM_MB=$(BOOT_RAM_MB)" \
	  -LDFLAGS "$(CURDIR)/$(SOFTFLOAT)"

boot-sim: $(BOOT_SIM)

# The FPU alone, against SoftFloat: every operation, rounding mode and many edge cases
FPU_SIM := obj_fpu/Vfpu
$(FPU_SIM): rtl/pkg/riscv_mclass_pkg.sv rtl/backend/fpu.sv tb/tb_fpu.cpp tb/rv64_iss.hpp $(SOFTFLOAT)
	verilator -O2 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style --Mdir obj_fpu \
	  --top-module fpu rtl/pkg/riscv_mclass_pkg.sv rtl/backend/fpu.sv tb/tb_fpu.cpp \
	  -CFLAGS "-O2 -std=c++17 -I$(CURDIR)/tb -I$(SF_INC)" -LDFLAGS "$(CURDIR)/$(SOFTFLOAT)"

fpu-test: $(FPU_SIM)
	$(FPU_SIM) +count=300000 +seed=$(SEED)

lint:
	verilator --lint-only -Wall $(VFLAGS) --top-module riscv_quad_cluster $(RTL)

$(SIM): $(RTL) tb/*.cpp tb/*.hpp $(SOFTFLOAT)
	verilator -O2 --cc --exe --build -j $(JOBS) -Wno-fatal -Wno-lint -Wno-style +define+BRV_TRACE $(VFLAGS) \
	  --top-module riscv_quad_cluster $(RTL) tb/tb_quad_cluster.cpp \
	  -CFLAGS "-O1 -std=c++17 -I$(CURDIR)/tb -I$(SF_INC)" -LDFLAGS "$(CURDIR)/$(SOFTFLOAT)"

build: $(SIM)

random: $(SIM)
	$(SIM) +random=$(SEED) +count=$(COUNT) +items=$(ITEMS)

build/riscv-tests:
	git clone --recursive https://github.com/riscv-software-src/riscv-tests build/riscv-tests
	cd build/riscv-tests && git checkout -q $(RVTESTS_COMMIT) && git submodule update -q --init --recursive

isa: $(SIM) build/riscv-tests
	mkdir -p build/isa
	cd build/riscv-tests/isa && for s in rv64ui rv64um rv64ua rv64uc rv64uf rv64ud rv64mi rv64si; do for f in $$s/*.S; do \
	  n=$$s-p-$$(basename $$f .S); case " $(ISA_SKIP) " in *" $$n "*) continue;; esac; \
	  $(RVGCC) $(RVFLAGS) -fvisibility=hidden -I../env/p -Imacros/scalar -T../env/p/link.ld $$f -o $(CURDIR)/build/isa/$$n || exit 1; \
	done; done
	cd build/riscv-tests/isa && for s in rv64ui rv64um rv64ua rv64uc rv64uf rv64ud; do for f in $$s/*.S; do \
	  n=$$s-v-$$(basename $$f .S); case " $(ISA_SKIP) " in *" $$n "*) continue;; esac; \
	  $(RVGCC) $(RVFLAGS) -fvisibility=hidden -DENTROPY=0x$$(echo $$n | md5sum | cut -c 1-7) -std=gnu99 -O2 --specs=picolibc.specs \
	    -I../env/v -Imacros/scalar -T../env/v/link.ld ../env/v/entry.S ../env/v/*.c $$f -o $(CURDIR)/build/isa/$$n || exit 1; \
	done; done
	$(SIM) $$(for e in build/isa/*; do echo +elf=$$e; done) +maxcycles=2000000

sw: $(SIM)
	mkdir -p build/sw
	$(RVGCC) $(RVFLAGS) -O2 -ffreestanding -Wl,--no-warn-rwx-segments -T sw/link.ld sw/crt0.S sw/smp_demo.c -o build/sw/smp_demo.elf
	$(RVGCC) $(RVFLAGS) -Wl,--no-warn-rwx-segments -T sw/link.ld sw/pmp_test.S -o build/sw/pmp_test.elf
	$(RVGCC) $(RVFLAGS) -Wl,--no-warn-rwx-segments -T sw/link.ld sw/xpage_test.S -o build/sw/xpage_test.elf
	$(RVGCC) $(RVFLAGS) -Wl,--no-warn-rwx-segments -T sw/link.ld sw/irq_test.S -o build/sw/irq_test.elf
	$(SIM) +elf=build/sw/pmp_test.elf +elf=build/sw/xpage_test.elf +elf=build/sw/irq_test.elf +elf=build/sw/smp_demo.elf +maxcycles=20000000

test: lint random isa sw

dtb:
	mkdir -p build
	dtc -I dts -O dtb -o build/brians_riscv_quad.dtb dts/brians_riscv_quad.dts

fw:
	mkdir -p build
	$(RVGCC) -march=rv64im_zicsr -mabi=lp64 -O2 -Wall -c firmware/opensbi_brians_platform.c -o build/opensbi_brians_platform.o

clean:
	rm -rf obj_dir obj_boot* obj_fpu build
