#!/bin/bash
# Run pre-root.sh and pre-switch.sh, the last steps of the image that starts ztOS,
# against simulated phones: which partition do they open for writing, and when do they
# refuse? Needs no phone and no root. The kernel's side of it is in test-storage.py.
#
#   tests/test-root.sh        (in WSL)
#
# The shell and its commands are the phone's own busybox. devmem, blockdev, zufs and
# ztouch are replaced; the scripts' absolute paths are redirected to a temporary
# folder, nothing else in them changes.
set -u
HERE=$(cd "$(dirname "$0")/.." && pwd)
BUSYBOX=${BUSYBOX:-$HOME/ztos-f62/build/busybox-arm64}
ALL=$(mktemp -d)
trap 'rm -rf "$ALL"' EXIT
fails=0
say() { printf '%-6s %s\n' "$1" "$2"; [ "$1" = ok ] || fails=$((fails + 1)); }

mkdir "$ALL/bin"
"$BUSYBOX" --install -s "$ALL/bin" 2>/dev/null
[ -e "$ALL/bin/od" ] || for a in $("$BUSYBOX" --list); do ln -sf "$BUSYBOX" "$ALL/bin/$a"; done
rm -f "$ALL"/bin/{devmem,blockdev,killall}

label() {	# label <file> <label>: an ext4 superblock's magic number and name
	truncate -s 4096 "$1"
	printf '\x53\xef' | dd of="$1" bs=1 seek=$((1024 + 56)) conv=notrunc status=none
	printf '%-16s' "$2" | tr ' ' '\0' | dd of="$1" bs=1 seek=$((1024 + 120)) conv=notrunc status=none
}
disk() {	# disk <name> <unit>
	local d=$T/sys/devices/ufs/host0/target0:0:0/0:0:0:$2
	mkdir -p "$d/block/$1/queue"
	ln -s "../../../0:0:0:$2" "$d/block/$1/device"
	echo 4096 > "$d/block/$1/queue/logical_block_size"
	printf 'DEVNAME=%s\nDEVTYPE=disk\n' "$1" > "$d/block/$1/uevent"
	echo 1 > "$d/block/$1/ro"; echo 1 > "$T/marks/$1"
	ln -s "../../devices/ufs/host0/target0:0:0/0:0:0:$2/block/$1" "$T/sys/class/block/$1"
	head -c 4096 /dev/urandom > "$T/dev/$1"
}
part() {	# part <name> <unit> <partition name> <start> <size>, in 512-byte sectors
	local b=${1%%[0-9]*}
	local d=$T/sys/devices/ufs/host0/target0:0:0/0:0:0:$2/block/$b/$1
	mkdir -p "$d"
	printf 'DEVNAME=%s\nDEVTYPE=partition\nPARTNAME=%s\n' "$1" "$3" > "$d/uevent"
	echo "$4" > "$d/start"; echo "$5" > "$d/size"; echo 1 > "$d/ro"; echo 1 > "$T/marks/$1"
	ln -s "../../devices/ufs/host0/target0:0:0/0:0:0:$2/block/$b/$1" "$T/sys/class/block/$1"
	head -c 4096 /dev/urandom > "$T/dev/$1"
}
phone() {	# phone <name>: two disks like the F62's, ztOS installed
	T=$ALL/$1
	mkdir -p "$T/sys/class/block" "$T/dev" "$T/run" "$T/marks" "$T/proc"
	disk sda 0
	part sda12 0 boot 1000 200
	part sda29 0 cache 2000 8000
	part sda33 0 userdata 26214400 223346688
	part sda3 0 efs 640 320	# "sda3" is the beginning of "sda33"
	disk sdb 1
	part sdb1 1 userdata_old 48 800
	label "$T/dev/sda33" ZR_ARCH
	echo none > "$T/window"; echo /bin/zufs > "$T/proc/hotplug"
	echo 0xffffffff > "$T/keys"; echo ok > "$T/zufs"; echo ok > "$T/ztouch"
	echo 0xff39 > "$T/wtcon"; echo 0x5cfd > "$T/wtdat"
	: > "$T/log"; : > "$T/writes"; : > "$T/calls"
}

run() {	# run <script>...: one after the other, sourced as init does
	local f
	for f in wdt-pet.sh "$@"; do
		sed -e "s#/etc/zboot/wdt-pet#$T/wdt-pet.sh#" -e "s#/sys/class/block#$T/sys/class/block#g" -e "s#/sys/module/ufshcd_core/parameters/write_window#$T/window#g" \
			-e "s#/lib/modules/zboot/#$T/modules/#g" -e "s#/run/#$T/run/#g" -e "s#/dev/\([\$\"]\)#$T/dev/\1#g" -e "s#/proc/sys/kernel/hotplug#$T/proc/hotplug#g" \
			"$HERE/initramfs/$f" > "$T/$f"
	done
	cat > "$T/main" <<-'EOF'
		log() { echo "$*" >> "$T/log"; }
		arg() { case $1 in zboot.wdt) echo ztos ;; zboot.thermal) echo off ;; esac; }
		rescue() { log "RESCUE: $*"; exit 0; }
		devmem() {
			if [ $# -ge 3 ]; then echo "$1 $3" >> "$T/writes"; return; fi
			case $(printf '0x%08x' $(($1))) in
			0x15850004) cat "$T/keys" ;;
			0x10050000) cat "$T/wtcon" ;;
			0x10050004) cat "$T/wtdat" ;;
			*) echo 0x00000000 ;;
			esac
		}
		marks() {	# a partition reads as read-only when its disk is
			for m in "$T"/marks/*; do
				n=${m##*/}; v=$(cat "$m"); [ "$(cat "$T/marks/${n%%[0-9]*}")" = 0 ] || v=1
				echo "$v" > "$T/sys/class/block/$n/ro"
			done
		}
		blockdev() {
			n=${2##*/}
			echo "$1 $n" >> "$T/calls"
			[ -e "$T/stuck/$n" ] && return
			[ "$1" = --setro ] && echo 1 > "$T/marks/$n" || echo 0 > "$T/marks/$n"
			marks
		}
		zufs() { echo zufs >> "$T/calls"; echo "zufs: $(cat "$T/zufs")"; [ "$(cat "$T/zufs")" = ok ]; }
		ztouch() { echo "ztouch $1" >> "$T/calls"; echo "ztouch: $(cat "$T/ztouch")"; [ "$(cat "$T/ztouch")" = ok ]; }
		killall() { echo "killall $1" >> "$T/calls"; }
		# what pre-usb.sh leaves running
		tick() { while :; do echo "$1" >> "$T/ticks"; sleep 1; done; }
		if [ -n "$LOOPS" ]; then
			tick watch & USB_WATCH_PID=$!
			tick serial & SERIAL_SHELL_PID=$!
			sleep 1
		fi
	EOF
	for f; do printf '. "%s"\n[ -z "$PAUSE" ] || sleep 1\n' "$T/$f" >> "$T/main"; done
	echo '[ -z "$LOOPS" ] || cp "$T/ticks" "$T/ticks.then"' >> "$T/main"
	echo 'echo "$PAUSE" | { read -r s; [ -z "$s" ] || sleep "$s"; }; log END' >> "$T/main"
	env -i T="$T" PAUSE="${PAUSE:-}" LOOPS="${LOOPS:-}" PATH="$ALL/bin" "$ALL/bin/sh" "$T/main" > "$T/out" 2>&1
	grep -v Terminated "$T/out" | head -5
}
marked() { (cd "$T/sys/class/block" && for d in *; do [ "$(cat "$d/ro")" = 1 ] || echo -n "$d "; done); }

refused() {	# refused <what> <words in the log>: nothing opened, nothing after it
	T=$ALL/$1
	if grep -q "^RESCUE: .*$2" "$T/log" && [ "$(cat "$T/window")" = none ] && [ -z "$(marked)" ] && ! grep -q "ztouch\|setrw" "$T/calls"; then
		say ok "$3: $(sed -n 's/^RESCUE: //p' "$T/log")"
	else
		say FAIL "$3: window $(cat "$T/window"), writable: $(marked), log: $(tail -n 2 "$T/log" | tr '\n' ';')"
	fi
}

phone good
phone other-unit; disk sdc 5; part sdc7 5 userdata 80 1600; label "$T/dev/sdc7" ZR_ARCH
rm "$T/sys/class/block/sda33" "$T/marks/sda33" "$T/dev/sda33"
phone empty; head -c 4096 /dev/urandom > "$T/dev/sda33"
phone zeros; head -c 4096 /dev/zero > "$T/dev/sda33"
phone elsewhere; head -c 4096 /dev/urandom > "$T/dev/sda33"; label "$T/dev/sda29" ZR_ARCH
phone twice; label "$T/dev/sda29" ZR_ARCH
phone whole-disk; label "$T/dev/sda" ZR_ARCH
phone other-label; head -c 4096 /dev/zero > "$T/dev/sda33"; label "$T/dev/sda33" ZR_ARCH2
phone two-names; part sdb2 1 userdata 900 800
phone button; echo 0xffffffef > "$T/keys"
phone other-button; echo 0xfffffff7 > "$T/keys"
phone no-storage; echo "STOP: a clock is off" > "$T/zufs"
phone small-blocks; echo 512 > "$T/sys/class/block/sda/queue/logical_block_size"
phone odd-start; echo 26214401 > "$T/sys/class/block/sda33/start"
phone no-window; rm "$T/window"; ln -s /dev/null "$T/window"
phone lost-mark; echo 0 > "$T/marks/sdb"; echo 0 > "$T/marks/sdb1"
phone no-touch; echo "STOP: it does not answer" > "$T/ztouch"
for p in good other-unit empty zeros elsewhere twice whole-disk other-label two-names button other-button no-storage \
	small-blocks odd-start no-window lost-mark no-touch; do
	T=$ALL/$p; run pre-root.sh &
done
phone handover; mkdir -p "$T"/modules/{speed,battery}; touch "$T"/modules/speed/{one,two}.ko "$T/modules/battery/three.ko"; PAUSE=7 LOOPS=1 run early-ztos.sh pre-switch.sh &
phone no-watchdog; echo 0xff18 > "$T/wtcon"; run early-ztos.sh pre-switch.sh &
phone nobody; echo 0x00000000 > "$T/wtdat"; run pre-switch.sh &
wait

opened() {	# opened <phone> <range> <disk> <partition> <what>
	T=$ALL/$1
	if [ "$(cat "$T/window")" = "$2" ] && [ "$(marked)" = "$3 $4 " ] && grep -q "^END$" "$T/log" && grep -qx "ztouch on" "$T/calls" &&
		[ ! -s "$T/writes" ]; then
		say ok "$5: $(sed -n 's/^pre-root: \(.*may be written.*\)/\1/p' "$T/log")"
	else
		say FAIL "$5: window $(cat "$T/window"), writable: $(marked), log: $(tail -n 3 "$T/log" | tr '\n' ';')"
	fi
}
echo "== opened for writing"
opened good "0 3276800 27918336" sda sda33 "ztOS on userdata"
opened other-unit "5 10 200" sdc sdc7 "userdata on another disk"
opened other-button "0 3276800 27918336" sda sda33 "Volume Up held makes no difference"
opened no-touch "0 3276800 27918336" sda sda33 "no touchscreen"
grep -q "going on without the touchscreen: ztouch: STOP: it does not answer" "$ALL/no-touch/log" && say ok "and the log says why" || say FAIL "$(cat "$ALL/no-touch/log")"

echo "== refused, everything read-only"
refused empty "ztOS is not installed" "another file system on userdata"
refused zeros "ztOS is not installed" "an empty userdata"
refused other-label "ztOS is not installed" "a longer label"
refused elsewhere "should be on userdata" "ztOS on cache"
refused twice "should be on userdata" "ztOS on two partitions"
refused whole-disk "should be on userdata" "and on the disk itself"
refused two-names "should be on userdata" "two partitions named userdata"
refused no-storage "a clock is off" "the storage did not start"
refused small-blocks "4096-byte blocks" "another block size"
refused odd-start "4096-byte blocks" "a partition between two blocks"
refused button "Volume Down is held" "Volume Down held"
grep -q zufs "$ALL/button/calls" && say FAIL "it started the storage" || say ok "and the storage is not even started"
T=$ALL/no-window
grep -q "^RESCUE: the kernel does not open sda33" "$T/log" && [ -z "$(marked)" ] && say ok "the kernel does not take the range" || say FAIL "$(tail -n 2 "$T/log")"
T=$ALL/lost-mark
grep -q "^RESCUE: sdb1* is not marked" "$T/log" && [ -z "$(marked)" ] && say ok "a disk without its mark: all are read-only again" || say FAIL "$(marked) $(tail -n 2 "$T/log")"

echo "== handing over"; T=$ALL/handover
[ "$(sort "$T/writes" | uniq -c | tr -s ' ' | tr '\n' ';')" = " 1 0x10050008 0xffff; 1 268763144 0x5cfd;" ] &&
	say ok "no reload after the last one, which gives the longest time" || say FAIL "$(cat "$T/writes")"
[ -z "$(tr -d '\n' < "$T/proc/hotplug")" ] && grep -qx "killall zthermal" "$T/calls" && grep -q '^END$' "$T/log" &&
	say ok "the other guard stops, and the kernel calls zufs no more" || say FAIL "$(cat "$T/calls" "$T/proc/hotplug")"
grep -q watch "$T/ticks" && grep -q serial "$T/ticks" && cmp -s "$T/ticks" "$T/ticks.then" &&
	say ok "the two loops from the USB part stop as well" || say FAIL "$(wc -l "$T/ticks" "$T/ticks.then")"
[ "$(cd "$T/run" && find . -name '*.ko' | sort | tr '\n' ' ')" = "./zboot.battery/three.ko ./zboot.speed/one.ko ./zboot.speed/two.ko " ] &&
	say ok "the drivers for speed and battery are left for the system" || say FAIL "$(find "$T/run")"
for p in no-watchdog nobody; do
	T=$ALL/$p
	[ ! -s "$T/writes" ] && grep -q "no watchdog of uniLoader's" "$T/log" && say ok "$p: nothing written" || say FAIL "$p: $(cat "$T/writes" "$T/log")"
done

[ $fails = 0 ] && echo "ROOT_OK" || { echo "$fails failed"; exit 1; }
