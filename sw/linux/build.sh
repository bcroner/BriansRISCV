#!/bin/sh
# Build OpenSBI + Linux + a tiny /init for the BriansRISCV boot simulator.
#
#   sw/linux/build.sh [WORKDIR]       (default: build/linux)
#   make boot-sim
#   obj_boot/Vriscv_quad_cluster +bin=WORKDIR/fw_payload.bin@0x80000000 \
#       +maxcycles=600000000 +verbose '+input_after=brians# ' '+input=uname\n'
#
# Needs riscv64-unknown-elf-gcc (for /init), riscv64-linux-gnu-gcc (kernel,
# OpenSBI), dtc, git, flex, bison, bc. Fetches Linux 6.12 and OpenSBI 1.6.
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
W=$(mkdir -p "${1:-$ROOT/build/linux}" && cd "${1:-$ROOT/build/linux}" && pwd)
J=$(nproc)

# /init: freestanding rv64imac, raw syscalls (no FPU yet, so no standard libc)
riscv64-unknown-elf-gcc -march=rv64imac_zicsr -mabi=lp64 -O2 -static -nostdlib -ffreestanding \
    -fno-pic -mno-relax -Wall -o "$W/init" "$ROOT/sw/linux/init.c"
cat > "$W/initramfs.list" <<EOF
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
dir /proc 0755 0 0
file /init $W/init 0755 0 0
EOF

# device tree: 1 hart, 64 MB, matching make boot-sim
python3 "$ROOT/dts/make_dts.py" --harts 1 --ram-mb 64 > "$W/brians1.dts"
dtc -I dts -O dtb -o "$W/brians1.dtb" "$W/brians1.dts"

# kernel
[ -d "$W/linux" ] || git clone --depth 1 --branch v6.12 https://github.com/torvalds/linux "$W/linux"
mkdir -p "$W/kbuild"
sed "s|^CONFIG_INITRAMFS_SOURCE=.*|CONFIG_INITRAMFS_SOURCE=\"$W/initramfs.list\"|" \
    "$ROOT/sw/linux/brians_defconfig" > "$W/linux/arch/riscv/configs/brians_defconfig"
make -C "$W/linux" O="$W/kbuild" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- brians_defconfig
make -C "$W/linux" O="$W/kbuild" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- -j"$J" Image

# OpenSBI generic platform with the kernel as its payload and the DT embedded
[ -d "$W/opensbi" ] || git clone --depth 1 --branch v1.6 https://github.com/riscv-software-src/opensbi "$W/opensbi"
make -C "$W/opensbi" -j"$J" PLATFORM=generic CROSS_COMPILE=riscv64-linux-gnu- \
    PLATFORM_RISCV_ISA=rv64imac_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
    FW_FDT_PATH="$W/brians1.dtb" FW_PAYLOAD=y FW_PAYLOAD_PATH="$W/kbuild/arch/riscv/boot/Image" O="$W/sbi"
cp "$W/sbi/platform/generic/firmware/fw_payload.bin" "$W/fw_payload.bin"
echo "built $W/fw_payload.bin"
