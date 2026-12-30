#!/bin/sh
# zufs: start the Galaxy F62's internal storage, for reading only.
#
#   zufs                     check the clocks, load the driver, mark every disk
#                            read-only, check that, list the partitions
#   zufs check               is every disk still read-only?
#   zufs list                the partitions again: device, name, size, read-only
#   zufs sum <name> [bytes]  SHA-256 of a partition, or of its first bytes
#
# Adapted from kernel/beyond1lte/zufs-b1lte.sh of github.com/x13alx/ztOS-beyond1lte
# (f7c94c8, GPL-3.0), which came from omonullos-beyondx (b05e159). Its ways of
# making a partition writable are left out.
#
# Two things keep the storage as it is. The kernel's storage core refuses every
# command that would change the chip (kernel/ufs-read-only.patch); no setting
# turns that off. And each disk is marked read-only as it appears: the kernel
# calls this script for it (/proc/sys/kernel/hotplug).
#
# The storage controller has no power switch of its own, but reading it while
# one of its clocks is off hangs the phone. So each read goes to the kernel log
# first, where recovery finds it, and nothing is loaded if a clock is off.

MOD=/lib/modules/zboot/ufs-exynos9820.ko
HOST=/sys/bus/platform/devices/13d60000.ufs
HOTPLUG=/proc/sys/kernel/hotplug

pm() {
	echo "zboot| zufs: $*" > /dev/kmsg 2>/dev/null
}

# --- called by the kernel: the subsystem as argument, the rest in the environment
if [ "$1" = block ] && [ -n "$ACTION" ]; then
	case "$ACTION:$DEVNAME" in
	add:sd*) blockdev --setro "/dev/$DEVNAME" && pm "$DEVNAME marked read-only" || pm "$DEVNAME NOT marked read-only" ;;
	esac
	exit 0
fi
[ -z "$ACTION" ] || exit 0

say() {
	echo "zufs: $*"
	pm "$*"
}

stop() {
	say "STOP: $*"
	exit 1
}

rd() {	# rd <name> <address>: read 32 bits, logged first
	pm "rd $1 $2"
	v=$(devmem "$2" 32 2>/dev/null)
	echo "zufs: $1 [$2] = ${v:-?}"
}

# A clock gate is off only when bit 20 (manual) is set and bit 21 is not.
on() {
	[ -n "$1" ] && [ $(( ($1 >> 20) & 3 )) -ne 1 ]
}

disks() {	# every disk and partition there is, one name a line
	for b in /sys/class/block/sd*; do
		[ -e "$b" ] && echo "${b##*/}"
	done
}

setro() {	# each has a flag of its own: a partition's would not follow the disk's back
	for d in $(disks); do blockdev --setro "/dev/$d"; done
}

check() {
	n=0 bad=
	for d in $(disks); do
		n=$((n + 1))
		[ "$(blockdev --getro "/dev/$d")" = 1 ] && [ "$(cat "/sys/class/block/$d/ro")" = 1 ] || bad="$bad $d"
	done
	[ $n -gt 0 ] || { say "no disks"; return 1; }
	[ -z "$bad" ] || { say "WRITABLE:$bad"; return 1; }
	say "$n disks and partitions, all read-only"
}

list() {
	for d in $(disks); do
		p=$(sed -n 's/^PARTNAME=//p' "/sys/class/block/$d/uevent")
		echo "$d ${p:--} $(( $(cat "/sys/class/block/$d/size") / 2048 )) MB ro=$(cat "/sys/class/block/$d/ro")"
	done
}

sum() {	# sum <partition name> [bytes]
	d=
	for b in $(disks); do
		grep -qx "PARTNAME=$1" "/sys/class/block/$b/uevent" && d="$d $b"
	done
	set -- "$1" "$2" $d
	[ $# -eq 3 ] || { echo "zufs: $(($# - 2)) partitions named $1"; return 1; }
	if [ -n "$2" ]; then
		s=$(head -c "$2" "/dev/$3" | sha256sum)
	else
		s=$(sha256sum < "/dev/$3")
	fi
	echo "${s%% *} $1 ${2:-all}"
}

case "$1" in
"") ;;
check) check; exit ;;
list) list; exit ;;
sum) [ $# -ge 2 ] || { echo "zufs sum <name> [bytes]"; exit 2; }; sum "$2" "${3:-}"; exit ;;
*) sed -n '4,8s/^# *//p' "$0"; exit 2 ;;
esac

if [ -d /sys/module/ufs_exynos9820 ]; then
	say "already loaded"
	setro
	check && list
	exit
fi

# --- is every clock on the way to the controller running? -------------------------
rd cmu_top.gate.fsys1_bus 0x1a242000; g1=$v
rd cmu_top.gate.fsys1_ufs_embd 0x1a242080; g2=$v
rd cmu_top.mux.fsys1_ufs_embd 0x1a241078; mux=$v
rd cmu_top.div.fsys1_ufs_embd 0x1a241864; div=$v
on "$g1" && on "$g2" || stop "a top clock gate of the storage block is off"
# PLL_SHARED4 / 2 / 2 = 166.5625 MHz, which the device tree states as fixed; the
# driver compares that with the controller's own 1 us tick and refuses if it is off
[ $((mux & 3)) -eq 3 ] && [ $((div & 7)) -eq 1 ] || stop "the storage clock is not the expected one"
rd cmu_fsys1.mux.bus_user 0x13c00100
rd cmu_fsys1.mux.ufs_embd_user 0x13c00180
rd cmu_fsys1.gate.sysreg_pclk 0x13c02084; g1=$v
rd cmu_fsys1.gate.ufs_aclk 0x13c02094; g2=$v
rd cmu_fsys1.gate.ufs_unipro 0x13c02098; g3=$v
rd cmu_fsys1.gate.ufs_fmp 0x13c0209c; g4=$v
on "$g1" && on "$g2" && on "$g3" && on "$g4" || stop "a clock gate of the storage controller is off"
rd pmu.ufs_phy_ctrl 0x15860724
rd sysreg_fsys1.io_coherency 0x13c10700
rd ufs.version 0x13d60008
rd ufs.status 0x13d60030
rd ufs.1us_to_cnt 0x13d6110c

# --- the protection goes up before the driver ----------------------------------------
zcat /proc/config.gz | grep -qx CONFIG_SCSI_UFSHCD_READ_ONLY=y || stop "this kernel has no read-only guard"
[ -w $HOTPLUG ] || stop "no $HOTPLUG"
echo /bin/zufs > $HOTPLUG
[ "$(cat $HOTPLUG)" = /bin/zufs ] || stop "the kernel will not call zufs for new disks"

pm "insmod"
insmod $MOD clkgate=1 awake=1 || stop "the driver did not load"
# The link stays awake until the system lets it sleep (f62-storage there), and always here
[ -w $HOST/rpm_lvl ] && echo 0 > $HOST/rpm_lvl

# The disks appear one after the other. Wait until none has come for 2 s.
i=0 last= same=0
while [ $i -lt 60 ] && [ $same -lt 8 ]; do
	sleep 0.25
	i=$((i + 1)) now=$(disks)
	if [ -n "$now" ] && [ "$now" = "$last" ]; then same=$((same + 1)); else same=0; fi
	last=$now
done
setro
[ -n "$last" ] || { dmesg | grep -iE 'ufs|scsi' | tail -n 40; stop "no disk appeared within 15 s"; }
check || exit 1
list
