#!/bin/sh
# Write the initramfs file list for BusyBox: mkinitramfs.sh BUSYBOX INIT_SH > list
BB=$1; INIT=$2
cat <<LIST
dir /dev 0755 0 0
nod /dev/console 0600 0 0 c 5 1
dir /proc 0755 0 0
dir /sys 0755 0 0
dir /tmp 1777 0 0
dir /root 0700 0 0
dir /bin 0755 0 0
dir /sbin 0755 0 0
dir /usr 0755 0 0
dir /usr/bin 0755 0 0
dir /usr/sbin 0755 0 0
file /bin/busybox $BB 0755 0 0
file /init $INIT 0755 0 0
LIST
for a in sh ash ls cat echo uname mount umount ps dmesg free uptime df mkdir rm cp mv ln \
         head tail wc grep sed awk sort uniq tr cut date sleep true false test expr seq printf \
         env id hostname whoami vi top kill sync time dc bc md5sum sha256sum basename dirname; do
  echo "slink /bin/$a /bin/busybox 0777 0 0"
done
