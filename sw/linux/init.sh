#!/bin/sh
# /init for the BusyBox userspace: mount the pseudo filesystems, say hello,
# and run a shell on the console.
/bin/busybox mount -t proc proc /proc
/bin/busybox mount -t sysfs sysfs /sys
/bin/busybox mount -t devtmpfs devtmpfs /dev 2>/dev/null
echo
echo "*** BriansRISCV: BusyBox userspace (glibc, RV64GC) is running ***"
echo
exec /bin/busybox setsid -c /bin/sh -l
