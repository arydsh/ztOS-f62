# Is all there that ztOS will rely on? For the rescue shell of the image that starts
# ztOS, while the phone still has something else on USERDATA:
#
#   rescue-shell.ps1 -Script f62-port\scripts\ztos-check.sh -Seconds 240
#
# Eight cores, nearly all of the memory, the heat while they work, and the storage. There
# one block of 4096 bytes in the middle of USERDATA gets noise and, right after that, what
# it held before. The kernel has to refuse everything else; that is tried with the next
# block and its own content, so that nothing changes even if the guard fails.
#
# If the phone hangs it goes back to recovery by itself. The end of the kernel's log, with
# what was found until then, is in /sys/fs/pstore/pmsg-ramoops-0 there.

bad=0
keep() { echo "$*"; echo "ztos-check: $*" > /dev/kmsg; }
ok() { keep "ok     $*"; }
fail() { keep "FAIL   $*"; bad=$((bad + 1)); }
hottest() { ztemp | tr ' ' '\n' | grep -E '^[0-9]+\.[0-9]$' | cut -d. -f1 | sort -n | tail -n 1; }
B=/sys/class/block
WINDOW=/sys/module/ufshcd_core/parameters/write_window

keep "=== $(uname -r), $(cut -d' ' -f1 /proc/uptime) s after the start"
[ -r $WINDOW ] || { echo "STOP: the image that starts ztOS is not running here"; exit 1; }
cores=$(cat /sys/devices/system/cpu/online)
mem=$(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
[ "$cores" = 0-7 ] && ok "all eight cores are on" || fail "cores: $cores"
[ "$mem" -gt 7000 ] && ok "$mem MB of memory" || fail "only $mem MB of memory"
grep -q "thermal: guard on" /run/zboot.log && ok "the heat guard is on: $(ztemp)" || fail "no heat guard: $(grep thermal: /run/zboot.log | tail -n 1)"
grep -q "wdt: reloading" /run/zboot.log && ok "the watchdog is armed and kept quiet" || fail "$(grep wdt: /run/zboot.log | tail -n 1)"
why=$(sed -n 's/.*rescue shell: //p' /run/zboot.log | tail -n 1)
case $why in "ztOS is not installed"*) ok "it found no ztOS and stopped here" ;; *) fail "it stopped for another reason: $why" ;; esac

# --- the storage -----------------------------------------------------------------------
p=$(grep -lx PARTNAME=userdata $B/sd*/uevent)
p=${p%/uevent}
p=${p##*/}
d=${p%%[0-9]*}
unit=$(readlink -f "$B/$d/device")
unit=${unit##*:}
at=$((($(cat "$B/$p/start") + $(cat "$B/$p/size") / 2) / 8))	# in 4096-byte blocks
read_at() { dd if="/dev/$d" of="$2" bs=4096 skip="$1" count=1 iflag=direct 2>/dev/null; }
write_at() { dd if="$2" of="/dev/$d" bs=4096 seek="$1" count=1 oflag=direct conv=fsync 2>/dev/null; }
put() { write_at "$1" "$2" && read_at "$1" /run/block3 && cmp -s "$2" /run/block3; }
refused() { dmesg | grep -c "read-only: refused SCSI command"; }
if [ -z "$p" ] || ! read_at $at /run/block1 || ! read_at $((at + 1)) /run/block2 || [ "$(wc -c < /run/block2)" != 4096 ]; then
	fail "the storage cannot be read (userdata: ${p:-none})"
elif [ "$(cat $WINDOW)" != none ] || grep -qv 1 $B/sd*/ro; then
	fail "the storage is not read-only: $(cat $WINDOW), $(grep -l 0 $B/sd*/ro | tr '\n' ' ')"
else
	ok "all disks and partitions are read-only"
	before=$(refused)
	blockdev --setrw "/dev/$d"
	blockdev --setrw "/dev/$p"
	write_at $at /run/block1 && fail "a write got through before the kernel was told where" || ok "without their marks the kernel still refuses a write"
	echo "$unit $at 1" > $WINDOW
	head -c 4096 /dev/urandom > /run/new
	put $at /run/new && new=yes || new="no: $(dmesg | tail -n 1)"
	put $at /run/block1 || put $at /run/block1 || put $at /run/block1 && old=yes || old=no
	[ "$new" = yes ] && ok "block $at of $d, opened for writing, keeps what is written" || fail "writing block $at of $d: $new"
	[ $old = yes ] && ok "it has its old content again" || fail "block $at of $d does NOT have its old content again; that is in /run/block1"
	write_at $((at + 1)) /run/block2 && fail "the next block could be written too" || ok "the next block is refused"
	(echo "$unit 0 1000" > $WINDOW) 2>/dev/null
	[ "$(cat $WINDOW)" = "$unit $at 1" ] && ok "the opening cannot be moved" || fail "the opening moved to $(cat $WINDOW)"
	read_at $((at + 1)) /run/block3 && cmp -s /run/block2 /run/block3 || fail "the next block reads differently now"
	[ "$(refused)" -ge $((before + 2)) ] || fail "the kernel's log does not tell of the refusals"
	blockdev --setro "/dev/$p"
	blockdev --setro "/dev/$d"
fi

# --- cores, memory, heat ----------------------------------------------------------------
# Every piece has its own beginning, so that two places in memory that are really one
# show up as well. One core writes a piece, another reads it. Four busy big cores made an
# S10 5G about 3 C hotter every second, so from 60 C on they wait until it is below 52 C
# (a minute at most): the heat guard, which steps in at 75 C, should have nothing to do.
T=/run/memtest
SIZE=64	# MB in a piece
free=$(awk '/MemAvailable/ {print int($2 / 1024)}' /proc/meminfo)
n=$(((free - 700) / SIZE - 1))
mkdir -p $T
mount -t tmpfs -o size=$(((n + 2) * SIZE))m tmpfs $T
head -c ${SIZE}m /dev/urandom > $T/noise
keep "=== $n pieces of $SIZE MB, by eight cores at once"
(while [ -d $T ]; do
	t=$(hottest)
	echo "$t" >> /run/heat
	[ "$t" -lt 60 ] || touch /run/hot
	[ "$t" -ge 52 ] || rm -f /run/hot
	sleep 1
done) &
heat=$!
cool='w=0; while [ -e /run/hot ] && [ $((w += 1)) -le 60 ]; do sleep 1; done'
on() { taskset "$(printf %x $((1 << $1)))" sh -c "$2"; }
t0=$(cut -d. -f1 /proc/uptime)
for c in 0 1 2 3 4 5 6 7; do
	on $c "for i in \$(seq $c 8 $((n - 1))); do
		$cool
		{ echo piece \$i; cat $T/noise; } > $T/\$i && { echo piece \$i; cat $T/noise; } | sha256sum > $T/\$i.sum
	done" &
	pids="$pids $!"
done
wait $pids
t1=$(cut -d. -f1 /proc/uptime)
pids=
for c in 0 1 2 3 4 5 6 7; do
	on $(((c + 3) % 8)) "for i in \$(seq $c 8 $((n - 1))); do
		$cool
		[ \"\$(sha256sum < $T/\$i)\" = \"\$(cat $T/\$i.sum)\" ] && echo good >> $T/core$c || echo piece \$i >> $T/wrong
	done" &
	pids="$pids $!"
done
wait $pids
t2=$(cut -d. -f1 /proc/uptime)
good=$(cat $T/core? 2>/dev/null | grep -c good)
[ "$(ls $T/core? | grep -c .)" = 8 ] || fail "not every core has read its part"
if [ "$good" = $n ] && [ ! -e $T/wrong ]; then
	ok "$((n * SIZE)) MB written by one core and read by another, all right ($((t1 - t0)) + $((t2 - t1)) s)"
else
	fail "memory or a core is at fault: $good of $n pieces are right; wrong: $(tr '\n' ' ' < $T/wrong)"
fi
umount $T
rmdir $T
kill $heat 2>/dev/null
top=$(sort -n /run/heat | tail -n 1)
rm -f /run/heat /run/hot
[ -n "$top" ] && [ "$top" -lt 85 ] && ok "at most $top C meanwhile, now $(ztemp)" || fail "it got too hot: $top C"

wrong=$(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops|Bad page|SError|link startup failed|I/O error, dev sd.*READ')
[ "$wrong" = 0 ] && ok "no fault in the kernel's log" || fail "$(dmesg | grep -E 'Unable to handle|Internal error|BUG:|WARNING:|Oops|Bad page|SError|link startup|I/O error' | head -n 3)"
[ $bad = 0 ] && keep ZTOS_CHECK_OK || { keep "ZTOS_CHECK_FAILED ($bad)"; exit 1; }
