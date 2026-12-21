#!/bin/sh
# Build OpenSBI + Linux + a BusyBox userspace for the BriansRISCV boot simulator.
#
#   sw/linux/build.sh [WORKDIR]       (default: build/linux)
#   MINIMAL=1 sw/linux/build.sh        the freestanding sw/linux/init.c instead of BusyBox
#   HARTS=4 sw/linux/build.sh          device tree for 4 harts (run with make boot-sim BOOT_HARTS=4)
#   make boot-sim
#   obj_boot/Vriscv_quad_cluster +bin=WORKDIR/fw_payload.bin@0x80000000 \
#       +maxcycles=900000000 +verbose '+input_after= # ' '+input=uname -a\n'
#
# Needs riscv64-unknown-elf-gcc, riscv64-linux-gnu-gcc with its static glibc
# (libc6-dev-riscv64-cross), dtc, git, flex, bison, bc. Fetches Linux 6.12,
# OpenSBI 1.6 and BusyBox 1.36.1.
set -e
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
W=$(mkdir -p "${1:-$ROOT/build/linux}" && cd "${1:-$ROOT/build/linux}" && pwd)
J=$(nproc)

if [ -n "$MINIMAL" ]; then
    # /init: freestanding rv64imac, raw syscalls, no libc
    riscv64-unknown-elf-gcc -march=rv64imac_zicsr -mabi=lp64 -O2 -static -nostdlib -ffreestanding \
        -fno-pic -mno-relax -Wall -o "$W/init" "$ROOT/sw/linux/init.c"
    printf '%s\n' "dir /dev 0755 0 0" "nod /dev/console 0600 0 0 c 5 1" "dir /proc 0755 0 0" \
        "file /init $W/init 0755 0 0" > "$W/initramfs.list"
else
    # BusyBox, static against glibc for RV64GC (the standard distro target)
    [ -d "$W/busybox" ] || git clone --depth 1 --branch 1_36_1 https://github.com/mirror/busybox "$W/busybox"
    make -C "$W/busybox" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- defconfig
    sed -i 's/^# CONFIG_STATIC is not set/CONFIG_STATIC=y/; s/^CONFIG_TC=y/# CONFIG_TC is not set/' "$W/busybox/.config"
    make -C "$W/busybox" ARCH=riscv CROSS_COMPILE=riscv64-linux-gnu- -j"$J"
    sh "$ROOT/sw/linux/mkinitramfs.sh" "$W/busybox/busybox" "$ROOT/sw/linux/init.sh" > "$W/initramfs.list"
fi

# device tree: HARTS harts (default 1), 64 MB, matching make boot-sim BOOT_HARTS=...
H=${HARTS:-1}
python3 "$ROOT/dts/make_dts.py" --harts "$H" --ram-mb 64 > "$W/brians$H.dts"
dtc -I dts -O dtb -o "$W/brians$H.dtb" "$W/brians$H.dts"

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
    PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei PLATFORM_RISCV_ABI=lp64 \
    FW_FDT_PATH="$W/brians$H.dtb" FW_PAYLOAD=y FW_PAYLOAD_PATH="$W/kbuild/arch/riscv/boot/Image" O="$W/sbi"
cp "$W/sbi/platform/generic/firmware/fw_payload.bin" "$W/fw_payload.bin"
echo "built $W/fw_payload.bin"
