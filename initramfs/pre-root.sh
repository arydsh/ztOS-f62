# Galaxy F62, the image that starts ztOS: sourced by init as /etc/zboot/pre-root, right
# before it looks for the system, with its log() and rescue() at hand.
#
# One partition may be written: USERDATA, and only if ztOS is installed there. The
# kernel refuses every write (kernel/ufs-read-only.patch) until this script names the
# partition's blocks (kernel/ufs-write-window.patch), which works once per start. If
# anything is not as it should be, nothing is named and nothing is mounted: the phone
# stays in the rescue shell with its storage read-only.
#
# Adapted from kernel/beyond1lte/pre-root.sh of github.com/x13alx/ztOS-beyond1lte
# (f7c94c8, GPL-3.0).

BLOCK=/sys/class/block
WINDOW=/sys/module/ufshcd_core/parameters/write_window
SB=/run/superblock

# Volume Down held while the phone starts: no further than the rescue shell. The pin is
# bit 4 of port gpa0, low while the button is down.
keys=$(devmem 0x15850004 32)
log "pre-root: buttons $keys"
[ -z "$keys" ] || [ $((keys & 0x10)) -ne 0 ] || rescue "Volume Down is held"

log "pre-root: starting the storage, read-only"
zufs > /run/zufs.log 2>&1 || rescue "the storage did not start: $(tail -n 1 /run/zufs.log)"

bytes() {	# bytes <offset> <number>: of the superblock, in hexadecimal
	echo $(od -v -An -tx1 -j "$1" -N "$2" $SB)
}

has_ztos() {	# an ext file system labelled ZR_ARCH, and nothing after those letters
	dd if="/dev/$1" of=$SB bs=1024 skip=1 count=1 2>/dev/null &&
		[ "$(bytes 56 2)" = "53 ef" ] &&
		[ "$(bytes 120 16)" = "5a 52 5f 41 52 43 48 00 00 00 00 00 00 00 00 00" ]
}

ztos= userdata=
for p in $BLOCK/sd*; do
	d=${p##*/}
	has_ztos "$d" && ztos="$ztos $d"
	grep -qx PARTNAME=userdata "$p/uevent" && userdata="$userdata $d"
done
log "pre-root: ztOS is on${ztos:- nothing}, userdata is${userdata:- nothing}"
[ -n "$ztos" ] || rescue "ztOS is not installed; the storage stays read-only"
[ "$ztos" = "$userdata" ] || rescue "ztOS should be on userdata and nowhere else; the storage stays read-only"
part=${ztos# }
case $part in *[!a-z0-9]*) rescue "more than one userdata: $part" ;; esac

# the disk it is on, that disk's number, and the partition's place in 4096-byte blocks
disk=$(readlink -f $BLOCK/$part)
disk=${disk%/*}
disk=${disk##*/}
unit=$(readlink -f $BLOCK/$disk/device)
unit=${unit##*:}
first=$(cat $BLOCK/$part/start)
size=$(cat $BLOCK/$part/size)
[ "$(cat $BLOCK/$disk/queue/logical_block_size)" = 4096 ] && [ $((first % 8)) -eq 0 ] && [ $((size % 8)) -eq 0 ] ||
	rescue "$part is not made of 4096-byte blocks; the storage stays read-only"
range="$unit $((first / 8)) $((size / 8))"
echo "$range" > $WINDOW
[ "$(cat $WINDOW)" = "$range" ] || rescue "the kernel does not open $part for writing"

# The disks' own marks: off for this partition and its disk, which has to allow what a
# partition may do. On for all others, as zufs left them.
blockdev --setrw "/dev/$disk"
blockdev --setrw "/dev/$part"
for p in $BLOCK/sd*; do
	want=1
	case ${p##*/} in "$disk" | "$part") want=0 ;; esac
	[ "$(cat "$p/ro")" = $want ] || {
		for d in $BLOCK/sd*; do blockdev --setro "/dev/${d##*/}"; done
		rescue "${p##*/} is not marked as it should be; all are read-only again"
	}
done
log "pre-root: $part may be written (unit, first block, blocks: $range), nothing else"

# Without it ztOS still starts, and can be reached over USB.
log "pre-root: starting the touchscreen"
ztouch on > /run/ztouch.log 2>&1 || log "pre-root: going on without the touchscreen: $(tail -n 1 /run/ztouch.log)"
