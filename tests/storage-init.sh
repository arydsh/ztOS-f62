#!/bin/sh
# The only program of the emulated phone in tests/test-storage.py. Starts the
# storage as on the phone, then does its best to change it.
/bin/busybox --install -s /bin
mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev
mount -t tmpfs tmpfs /run
mkdir -p /mnt
MODE=$(sed -n 's/.*\bmode=\([a-z]*\).*/\1/p' /proc/cmdline)
echo "BEGIN $MODE $(uname -r)"

# Linux names the disks in the order in which it is done with them, and on a busy PC that is not
# always the same: A is the one with the partitions, B the other one
disks() {
	for d in /sys/class/block/sd?; do
		if [ -e "$d/${d##*/}1" ]; then A=${d##*/}; else B=${d##*/}; fi
	done
	echo "DISKS $A $B"
}

# what the phone's registers read on 29 December 2026, for zufs's clock checks
devmem() {
	case $1 in
	0x1a242000|0x1a242080|0x13c02084|0x13c02094|0x13c02098|0x13c0209c) echo 0x00200000 ;;
	0x1a241078) echo 0x00000003 ;;
	0x1a241864) echo 0x00000001 ;;
	0x13c00100|0x13c00180) echo 0x00000010 ;;
	0x15860724) echo 0x00050001 ;;
	0x13c10700) echo 0x00000011 ;;
	0x13d60008) echo 0x00000300 ;;
	0x13d60030) echo 0x0000010F ;;
	0x13d6110c) echo 0x000000A6 ;;
	esac
}

(
	# one clock gate shut: the script has to stop before the driver
	devmem() { echo 0x00100000; }
	set --
	. /bin/zufs
)
echo "RESULT zufs_clock_off $? loaded=$(ls /sys/class/block | grep -c '^sd')"

( set --; . /bin/zufs )
echo "RESULT zufs $?"
if [ "$MODE" = control ]; then	# zufs refuses this kernel; load the driver anyway
	insmod /lib/modules/zboot/ufs-exynos9820.ko
	sleep 4
fi
disks
echo "PARTS"
/bin/zufs list
echo "PARTS_END"
/bin/zufs check
echo "RESULT zufs_check $?"
echo "SUM $(/bin/zufs sum boot)"
echo "SUM $(/bin/zufs sum boot 1048576)"
echo "MARKED $(dmesg | grep -c 'zufs: sd[a-z0-9]* marked read-only')"

try() {	# try <name> <command>...
	n=$1
	shift
	"$@" > /run/out 2>&1
	echo "RESULT $n $? $(tr '\n' ' ' < /run/out | cut -c1-110)"
}
fill() { tr '\0' '\132' < /dev/zero | dd of="$1" bs=4096 seek="$2" count=2 iflag=fullblock $3 2>&1; }
files() { mount -t ext4 "$1" /mnt && echo changed > /mnt/new && sync && umount /mnt; }

[ "$MODE" = control ] || try flagged_write fill /dev/$A 300 oflag=direct
for d in /dev/sd*; do blockdev --setrw "$d"; done	# someone takes the marks away
try writable_again sh -c '! /bin/zufs check'
try write_disk fill /dev/$A 300 oflag=direct
try write_partition fill /dev/${A}3 40 conv=fsync
try write_second_disk fill /dev/$B 10 oflag=direct
try discard blkdiscard -o 8388608 -l 1048576 /dev/${A}3
try write_files files /dev/${A}2
umount /mnt 2>/dev/null
/bin/storage-attack /dev/$A
echo "REFUSED_SETTINGS $(dmesg | grep 'refused setting' | sed 's/.*(//;s/)//' | sort -u | tr '\n' ';')"
echo "FAULTS $(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops|call trace')"
echo 3 > /proc/sys/vm/drop_caches
echo "SUM_AFTER $(/bin/zufs sum boot)"
echo END
sync
poweroff -f
