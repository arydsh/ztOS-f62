#!/bin/bash
# Test f62-memory, which gives ztOS control of the speed of the memory, f62-storage, which lets the
# storage sleep in between, and f62-rest, for the parts of the chip that have nothing to do: when
# they do, and what they say. Their places are made here; insmod only does as if. What the drivers
# do is in run-emulator.py --memory, and a storage that does sleep in test-system.py.
#
#   test-memory.sh        (in WSL)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "${W:?}"' EXIT
n=0
ok() { n=$((n + 1)); echo "  ok: $*"; }
die() { echo "FAILED: $*" >&2; tail -n 20 "$W/said" "$W/done" "$W/out" >&2 || true; exit 1; }

for f in sbin/f62-{memory,storage,rest} lib/zboot/try.sh; do	# every absolute path they use, below $W
	sed -E "s#/usr/local/lib/zboot/#$W/#; s#/usr/local/sbin/#$W/bin/#; s#(^|[^#[:alnum:]_.}/-])/(etc|run|var|proc|sys|dev)/#\1$W/\2/#g" "$PORT/ztos/samsung-f62/overlay/usr/local/$f" > "$W/${f##*/}"
	! sed 1d "$W/${f##*/}" | grep -v '^#' | grep -oE '(^|[^[:alnum:]_.}])/(etc|run|var|proc|sys|dev|usr)/' || die "a path is still the real one"
done
mkdir -p "$W/bin" "$W/etc/ztos"
P=$W/sys/module/f62_memory/parameters U=$W/sys/module/ufs_exynos9820
D=$U/drivers/platform:exynos9820-ufs/13d60000.ufs K=$W/var/lib/zboot
cat > "$W/bin/insmod" <<-END
	#!/bin/sh
	echo "\$*" | sed 's#.*/##' >> "$W/done"
	m=\$(basename "\$1" .ko | tr - _)
	[ ! -e "$W/wrong/insmod-\$m" ] || exit 1
	[ -e "\$1" ] || { echo "insmod: no \$1" >&2; exit 1; }
	mkdir -p "$W/sys/module/\$m/parameters"
	[ \$m != f62_rest ] || cp "$W/rests" "$W/sys/module/f62_rest/parameters/rest"
	[ \$m = f62_memory ] && [ ! -e "$W/wrong/no-memory" ] || exit 0
	echo 2093000 534000 534000 > "$P/now_khz"
END
chmod +x "$W"/bin/*
boot() {	# boot [what is wrong]...: a new start of the phone, after f62-speed; what is on its storage stays
	rm -rf "${W:?}"/{sys,run,dev,wrong}
	mkdir -p "$W"/{sys/module/{exynos_mailbox,acpm_protocol},run/zboot.speed,run/zboot.memory,run/zboot.rest,dev,wrong} "$D" "$U/parameters"
	touch "$W/run/zboot.memory/f62_memory.ko" "$W/run/zboot.rest/f62_rest.ko" "$W"/run/zboot.speed/{exynos-mailbox,acpm-protocol}.ko
	echo 0 > "$D/clkgate_enable"; echo 150 > "$D/clkgate_delay_ms"; echo 0 > "$U/parameters/sleeps"
	: > "$W/done"
	for f in "$@"; do touch "$W/wrong/$f"; done
}
run() {	# run memory|storage|rest [verb]: its exit code in $rc
	rc=0
	: > "$W/dev/kmsg"
	PATH="$W/bin:$PATH" sh "$W/f62-$1" ${2:-} > "$W/out" 2>&1 || rc=$?
	cat "$W/dev/kmsg" > "$W/said"
}
did() { [ "$(tr '\n' ' ' < "$W/done")" = "$1" ]; }
says() { grep -q "$1" "$W/said"; }
link() { [ "$(cat "$D/clkgate_enable") $(cat "$D/clkgate_delay_ms")" = "$1" ]; }

echo "-- the memory's speed"
boot; run memory start; [ $rc = 0 ] && did "" && says "no $W/etc/ztos/f62-memory" && [ ! -e "$K/memory" ] || die "without a file that allows it"
echo off > "$W/etc/ztos/f62-memory"
boot; run memory start; [ $rc = 0 ] && did "" && says off && [ ! -e "$K/memory" ] || die "off"
for line in "" "# on" "yes" "least=1 on"; do
	echo "$line" > "$W/etc/ztos/f62-memory"
	boot; run memory start; [ $rc = 1 ] && did "" && says "neither on nor off" && [ ! -e "$K/memory" ] || die "for '$line'"
done
ok "nothing is loaded without /etc/ztos/f62-memory, nor when it says anything else than on"
cp "$PORT"/ztos/samsung-f62/overlay/etc/ztos/f62-{memory,storage} "$W/etc/ztos/"
boot; rm "${W:?}/run/zboot.memory/f62_memory.ko"; run memory start; [ $rc = 0 ] && did "" && says 'no drivers' && [ ! -e "$K/memory" ] || die "a boot image without the driver"
ok "nor with a boot image that has no driver"
boot; run memory start; [ $rc = 0 ] && did "f62_memory.ko send=1 " && says ': on, now at 2093000 kHz$' && [ "$(cat "$K/memory")" = "trying 1" ] || die "a usual start"
run memory good; [ $rc = 0 ] && [ ! -e "$K/memory" ] || die "good left $(cat "$K/memory")"
ok "with the image's own it is, after the speed's drivers, and noted until the start went well"
echo "on least=546000,200000,534000" > "$W/etc/ztos/f62-memory"
boot; rm -r "${W:?}"/sys/module/{exynos_mailbox,acpm_protocol}; run memory start
[ $rc = 0 ] && did "exynos-mailbox.ko acpm-protocol.ko f62_memory.ko send=1 least=546000,200000,534000 " || die "without the speed's drivers"; run memory good
ok "what the speed's drivers are needed for is loaded here when they are off; what follows \"on\" goes to the driver"
boot insmod-f62_memory; run memory start; [ $rc = 1 ] && says 'f62_memory was not loaded' || die "insmod that fails"; run memory good
boot no-memory; run memory start; [ $rc = 1 ] && says 'the driver did not start' || die "a driver that finds nothing it knows"; run memory good
ok "what does not work is reported"
boot; run memory start; boot; run memory start; [ $rc = 0 ] && did "" && says 'this one goes without' && [ "$(cat "$K/memory")" = "failed 1" ] || die "after a start that did not last"
rm "${K:?}/memory"
ok "after a start that did not last the next one goes without"
boot; run memory; [ $rc = 0 ] && grep -q '^not loaded: memory and buses run at full speed' "$W/out" || die "look, without the driver"
run memory start
echo "421000 200000 534000" > "$P/now_khz"; echo Y > "$P/send"; echo N > "$P/stopped"; echo 1234 > "$P/changes"; echo 310 > "$P/slowest_us"
echo "cores 442000 1222000 520000, graphics 0, storage 1, cable 0" > "$P/need"
printf 'memory 421000=9000 546000=0 676000=40 2093000=960\nbuses 200000=0 534000=0\n' > "$P/spent"
run memory
cat > "$W/want" <<-END
	memory 421 MHz, buses 200 MHz, the display's clock 534 MHz
	at work: cores at 442 1222 520 MHz, graphics no, storage yes, cable no
	memory since the start: 90 % at 421, 9 % at 2093 MHz
	buses since the start: not known yet
	1234 changes, the slowest took 310 us
END
[ $rc = 0 ] && cmp -s "$W/want" "$W/out" || die "look"
echo Y > "$P/stopped"; run memory; grep -q '^but nothing is changed: send=Y stopped=Y$' "$W/out" || die "look, after too many failures"
run memory what; [ $rc = 2 ] && grep -q 'f62-memory start' "$W/out" || die "an unknown word"
ok "without a word it says how fast they are, and for how long they were how fast"

echo "-- the storage's sleep"
mv "$W/etc/ztos/f62-storage" "$W/kept"
boot; run storage start; [ $rc = 0 ] && link "0 150" && [ ! -e "$K/storage" ] || die "without a file that allows it"
for line in "" "# on" "yes" "150 on" "on 1s" "on -1"; do
	echo "$line" > "$W/etc/ztos/f62-storage"
	boot; run storage start; [ $rc = 1 ] && link "0 150" && [ ! -e "$K/storage" ] || die "for '$line'"
done
echo off > "$W/etc/ztos/f62-storage"
boot; run storage start; [ $rc = 0 ] && link "0 150" && says ': off, as' && [ ! -e "$K/storage" ] || die "off"
mv "$W/kept" "$W/etc/ztos/f62-storage"
boot; rm "${U:?}/parameters/sleeps"; run storage start; [ $rc = 0 ] && link "0 150" && says 'stays awake' && [ ! -e "$K/storage" ] || die "a boot image that cannot"
run storage; [ $rc = 0 ] && grep -q 'never sleeps' "$W/out" || die "look, with such an image"
ok "it stays awake without /etc/ztos/f62-storage, when that says anything else than on, and with a boot image that cannot"
boot; run storage start; [ $rc = 0 ] && link "1 150" && says 'it may sleep after 150 ms$' && [ "$(cat "$K/storage")" = "trying 1" ] || die "a usual start"
run storage start; [ $rc = 0 ] && says 'it may already' && [ "$(cat "$K/storage")" = "trying 1" ] || die "a second time"
run storage good; [ $rc = 0 ] && [ ! -e "$K/storage" ] || die "good left a note"
echo 77 > "$U/parameters/sleeps"; run storage; [ $rc = 0 ] && [ "$(xargs < "$W/out")" = "it may sleep after 150 ms it did 77 times since the start" ] || die "look"
run storage stop; link "0 150" || die "stop"; run storage; grep -qx 'it stays awake' "$W/out" || die "look, after stop"
echo "on 500" > "$W/etc/ztos/f62-storage"; boot; run storage start; link "1 500" || die "another time"
ok "otherwise it may sleep, after the time that is asked for, and that is noted until the start went well"
boot; run storage start; [ $rc = 0 ] && link "0 150" && says 'this one goes without' && [ "$(cat "$K/storage")" = "failed 1" ] || die "after a start that did not last"
ok "after a start that did not last it stays awake"

echo "-- the parts of the chip that rest"
printf '%s\n' "buses 26 of 30" "memories 0 of 21" "npu1 off" "g2d off" "dpu on" "g3d on" > "$W/rests"
boot; run rest start; [ $rc = 0 ] && did "" && says "no $W/etc/ztos/f62-rest" && [ ! -e "$K/rest" ] || die "without a file that allows it"
cp "$PORT/ztos/samsung-f62/overlay/etc/ztos/f62-rest" "$W/etc/ztos/"
echo off > "$W/etc/ztos/f62-rest"
boot; run rest start; [ $rc = 0 ] && did "" && says ': off, as' && [ ! -e "$K/rest" ] || die "off"
for line in "" "# on" "buses" "buses on"; do
	echo "$line" > "$W/etc/ztos/f62-rest"
	boot; run rest start; [ $rc = 1 ] && did "" && says "neither on nor off" && [ ! -e "$K/rest" ] || die "for '$line'"
done
ok "nothing is loaded without /etc/ztos/f62-rest, nor when it says anything else than on"
echo "on buses npu1 g2d" > "$W/etc/ztos/f62-rest"
boot; run rest; [ $rc = 0 ] && grep -q '^not loaded: every part of the chip is on' "$W/out" || die "look, without the driver"
run rest start; [ $rc = 0 ] && did "f62_rest.ko rest=buses,npu1,g2d " && [ "$(cat "$K/rest")" = "trying 1" ] || die "a usual start"
grep -qx "zboot| f62-rest: Samsung's settings for: buses; switched off: npu1 g2d; on: dpu g3d" "$W/said" || die "what it says about it"
run rest; [ $rc = 0 ] && [ "$(cat "$W/out")" = "Samsung's settings for: buses; switched off: npu1 g2d; on: dpu g3d" ] || die "look"
run rest start; [ $rc = 0 ] && says 'on already' || die "a second time"
run rest good; [ $rc = 0 ] && [ ! -e "$K/rest" ] || die "good left a note"
ok "what stands after \"on\" goes to the driver, and that is noted until the start went well"
echo "on memories npu1 g2 dpu" > "$W/etc/ztos/f62-rest"
boot; run rest start; [ $rc = 1 ] && says 'on: dpu g3d, not as asked: memories g2 dpu$' || die "some that were not done"; run rest good
boot insmod-f62_rest; run rest start; [ $rc = 1 ] && says 'f62_rest was not loaded' || die "insmod that fails"; run rest good
ok "what was not done is reported"
echo on > "$W/etc/ztos/f62-rest"; printf 'buses 0 of 30\ng2d on\n' > "$W/rests"
boot; run rest start; [ $rc = 0 ] && did "f62_rest.ko rest= " && says "settings for: nothing; switched off: nothing; on: g2d" || die "without a name"
boot; run rest start; [ $rc = 0 ] && did "" && says 'this one goes without' && [ "$(cat "$K/rest")" = "failed 1" ] || die "after a start that did not last"
run rest what; [ $rc = 2 ] && grep -q 'f62-rest start' "$W/out" || die "an unknown word"
ok "after a start that did not last everything stays on"
echo "MEMORY_OK ($n checks)"
