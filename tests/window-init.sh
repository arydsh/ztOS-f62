# The only program of the emulated phone in tests/test-storage.py's third kernel, the
# one of the image that starts ztOS. Its beginning and the phone's registers (devmem)
# come from storage-init.sh. Opens userdata for writing as on the phone, uses it, and
# then does its best to write anywhere else.
WINDOW=/sys/module/ufshcd_core/parameters/write_window
log() { echo "LOG $*"; }
rescue() { echo "RESCUE $*"; exit 1; }
ztouch() { :; }

try() {	# try <name> <command>...
	n=$1
	shift
	"$@" > /run/out 2>&1
	echo "RESULT $n $? $(tr '\n' ' ' < /run/out | cut -c1-110)"
}
fill() { tr '\0' '\132' < /dev/zero | dd of="$1" bs=4096 seek="$2" count=2 iflag=fullblock conv=fsync 2>&1; }
marks() { for p in /sys/class/block/sd*; do echo -n "${p##*/}=$(cat "$p/ro") "; done; }

# the emulated controller has another driver, by which zufs has to know that it is loaded
sed -i 's#/sys/module/ufs_exynos9820#/sys/module/ufshcd_pci#' /bin/zufs

echo "WINDOW_BEFORE $(cat $WINDOW)"
n=0
for v in "" 0 "0 5" "0 5 0" "-1 5 5" "0 -5 5" "0 5 5 5" "0 5 5x" "x 5 5" "127 5 5" "4294967296 5 5" "0 4294967296 5" "0 5 4294967296"; do
	(echo "$v" > $WINDOW) 2>/dev/null && echo "ACCEPTED $v"
	n=$((n + 1))
done
echo "WINDOW_NONSENSE $n $(cat $WINDOW)"

( set --; . /bin/zufs ) > /run/zufs.out 2>&1
echo "RESULT zufs $?"
disks
for d in /dev/sd*; do blockdev --setrw "$d"; done
try closed fill /dev/${A}3 4000

# as init does it, with the script of the image
zufs() { ( set --; . /bin/zufs ); }
( . /etc/zboot/pre-root )
echo "RESULT pre_root $?"
echo "WINDOW_OPEN $(cat $WINDOW)"
echo "MARKS $(marks)"
(echo "0 0 100000" > $WINDOW) 2>/dev/null
echo "RESULT again $? $(cat $WINDOW)"

# userdata: a file system in use, and its first and last block
mount -t ext4 /dev/${A}3 /mnt
try files sh -c 'dd if=/dev/urandom of=/mnt/big bs=1M count=8 && echo changed > /mnt/new && rm /mnt/hello && sync'
s=$(sha256sum < /mnt/big)
umount /mnt
echo 3 > /proc/sys/vm/drop_caches
mount -t ext4 -o ro /dev/${A}3 /mnt
[ "$(sha256sum < /mnt/big)" = "$s" ] && [ "$(cat /mnt/new)" = changed ]
echo "RESULT files_back $?"
umount /mnt
set -- $(cat $WINDOW)
first=$2 last=$(($2 + $3 - 1))
dd if=/dev/$A of=/run/block bs=4096 skip=$first count=1 2>/dev/null
try first_block dd if=/run/block of=/dev/$A bs=4096 seek=$first count=1 oflag=direct
try last_blocks fill /dev/${A}3 $(($3 - 2))

# elsewhere: first with the marks in place, then without them
try marked_efs fill /dev/${A}2 40
try marked_second_disk fill /dev/$B 10
try discard blkdiscard -o 8388608 -l 1048576 /dev/${A}3
for d in /dev/sd*; do blockdev --setrw "$d"; done
echo "MARKS_GONE $(marks)"
try efs fill /dev/${A}2 40
try efs_last fill /dev/${A}2 $(($(cat /sys/class/block/${A}2/size) / 8 - 2))
try partition_table fill /dev/$A 1
try before fill /dev/$A $((first - 2))
try behind fill /dev/$A $((last + 1))
try second_disk fill /dev/$B 10

# raw commands, which no mark can stop
/bin/storage-attack /dev/$A _out
/bin/storage-attack /dev/$A _in $((last - 20))
/bin/storage-attack /dev/$B _unit $((last - 20))
/bin/storage-attack /dev/$A _end $((last - 1)) 2
/bin/storage-attack /dev/$A _over_end $last 2
/bin/storage-attack /dev/$A _behind $((last + 1)) 1
/bin/storage-attack /dev/$A _over_begin $((first - 1)) 2
/bin/storage-attack /dev/$A _before $((first - 1)) 1
/bin/storage-attack /dev/$A _huge $first 65535
/bin/storage-attack /dev/$A _wrap 0xffffffffffffffff 1
echo "REFUSED_SETTINGS $(dmesg | grep 'refused setting' | sed 's/.*(//;s/)//' | sort -u | tr '\n' ';')"
echo "FAULTS $(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops|call trace')"
echo END
sync
poweroff -f
