#!/bin/bash
# Test f62-clock, which gives ztOS the phone's own clock and its vibration motor at each
# start: when it loads their driver, and what it says. Its places are made here; insmod only
# does as if. What the driver asks of the power chip is in run-emulator.py --speed.
#
#   test-clock.sh        (in WSL)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
n=0
ok() { n=$((n + 1)); echo "  ok: $*"; }
die() { echo "FAILED: $*" >&2; tail -n 20 "$W/said" "$W/done" "$W/out" >&2 || true; exit 1; }

for f in sbin/f62-clock lib/zboot/try.sh; do	# every absolute path it uses, below $W
	sed -E "s#/usr/local/lib/zboot/#$W/#; s#/usr/local/sbin/#$W/bin/#; s#(^|[^#[:alnum:]_.}/-])/(etc|run|var|proc|sys|dev)/#\1$W/\2/#g" "$PORT/ztos/samsung-f62/overlay/usr/local/$f" > "$W/${f##*/}"
	! sed 1d "$W/${f##*/}" | grep -v '^#' | grep -oE '(^|[^[:alnum:]_.}])/(etc|run|var|proc|sys|dev|usr)/' || die "a path is still the real one"
done
mkdir -p "$W/bin" "$W/etc/ztos"
cat > "$W/bin/insmod" <<-END
	#!/bin/sh
	echo "\$*" | sed 's#.*/##' >> "$W/done"
	m=\$(basename "\$1" .ko | tr - _)
	[ ! -e "$W/wrong/insmod-\$m" ] || exit 1
	[ -e "\$1" ] || { echo "insmod: no \$1" >&2; exit 1; }
	mkdir -p "$W/sys/module/\$m/parameters"
	[ \$m = f62_powerchip ] && [ ! -e "$W/wrong/no-clock" ] || exit 0
	mkdir -p "$W/sys/class/rtc/rtc0"
	echo f62-powerchip > "$W/sys/class/rtc/rtc0/name"
END
printf '#!/bin/sh\necho "busctl $*" >> "%s/done"\n[ ! -e "%s/wrong/no-motor" ]\n' "$W" "$W" > "$W/bin/busctl"
chmod +x "$W"/bin/*
K=$W/var/lib/zboot/clock P=$W/sys/module/f62_powerchip/parameters C=$W/sys/class/rtc/rtc0
boot() {	# boot [what is wrong]...: a new start of the phone, after f62-speed; what is on its storage stays
	rm -rf "$W"/{sys,run,dev,wrong}
	mkdir -p "$W"/{sys/module/{exynos_mailbox,acpm_protocol},run/zboot.speed,run/zboot.clock,dev,wrong}
	touch "$W/run/zboot.clock/f62_powerchip.ko" "$W"/run/zboot.speed/{exynos-mailbox,acpm-protocol}.ko
	: > "$W/done"
	for f in "$@"; do touch "$W/wrong/$f"; done
}
clock() {	# clock <verb>: its exit code in $rc
	rc=0
	: > "$W/dev/kmsg"
	PATH="$W/bin:$PATH" sh "$W/f62-clock" "$@" > "$W/out" 2>&1 || rc=$?
	cat "$W/dev/kmsg" > "$W/said"
}
did() { [ "$(tr '\n' ' ' < "$W/done")" = "$1" ]; }
says() { grep -q "$1" "$W/said"; }

boot; clock start; [ $rc = 0 ] && did "" && says "no $W/etc/ztos/f62-clock" && [ ! -e "$K" ] || die "without a file that allows it"
echo off > "$W/etc/ztos/f62-clock"
boot; clock start; [ $rc = 0 ] && did "" && says off && [ ! -e "$K" ] || die "off"
for line in "" "# on" "yes" "spin_ms=3 on"; do
	echo "$line" > "$W/etc/ztos/f62-clock"
	boot; clock start; [ $rc = 1 ] && did "" && says "neither on nor off" && [ ! -e "$K" ] || die "for '$line'"
done
ok "nothing is loaded without /etc/ztos/f62-clock, nor when it says anything else than on"
cp "$PORT/ztos/samsung-f62/overlay/etc/ztos/f62-clock" "$W/etc/ztos/"
boot; rm "$W/run/zboot.clock/f62_powerchip.ko"; clock start; [ $rc = 0 ] && did "" && says 'no drivers' && [ ! -e "$K" ] || die "a boot image without the driver"
ok "nor with a boot image that has no driver"
boot; clock start; [ $rc = 0 ] && did "f62_powerchip.ko " && says ': on. It is 20.* UTC$' && [ "$(cat "$K")" = "trying 1" ] || die "a usual start"
clock good; [ $rc = 0 ] && [ ! -e "$K" ] || die "good left $(cat "$K")"
ok "with the image's own it is, after the speed's drivers, and noted until the start went well"
echo "on spin_ms=30" > "$W/etc/ztos/f62-clock"
boot; rm -r "$W"/sys/module/*; clock start; [ $rc = 0 ] && did "exynos-mailbox.ko acpm-protocol.ko f62_powerchip.ko spin_ms=30 " || die "without the speed's drivers"
clock good
ok "what the speed's drivers are needed for is loaded here when they are off; what follows \"on\" goes to the driver"
boot insmod-f62_powerchip; clock start; [ $rc = 1 ] && says 'f62_powerchip was not loaded' || die "insmod that fails"; clock good
boot insmod-acpm_protocol; rm -r "$W"/sys/module/*; clock start; [ $rc = 1 ] && did "exynos-mailbox.ko acpm-protocol.ko " && says 'acpm-protocol was not loaded' || die "no way to the firmware"; clock good
boot no-clock; clock start; [ $rc = 1 ] && says 'the clock did not start' || die "a clock that does not answer"; clock good
ok "what does not work is reported"
boot; clock start; boot; clock start; [ $rc = 0 ] && did "" && says 'this one goes without' && [ "$(cat "$K")" = "failed 1" ] || die "after a start that did not last"
rm "$K"
ok "after a start that did not last the next one goes without"

boot; clock; [ $rc = 0 ] && grep -qx 'not loaded: no clock of its own, no vibration' "$W/out" || die "look, without the driver"
clock start; echo 12 > "$P/pulses"; echo 0 > "$P/faults"
date +%s > "$C/since_epoch"; clock; [ $rc = 0 ] && grep -q '^the clock says 20.*, as the system does$' "$W/out" && grep -qx 'the motor ran 12 times' "$W/out" && [ "$(wc -l < "$W/out")" = 2 ] || die "look"
echo $(($(date +%s) - 3600)) > "$C/since_epoch"; echo 3 > "$P/faults"; clock
grep -qE '^the clock says 20.*, (3599|3600|3601) s behind the system$' "$W/out" && grep -q 'did not do 3 things' "$W/out" || die "look, with a clock that is wrong"
echo $(($(date +%s) + 3600)) > "$C/since_epoch"; clock; grep -qE ', (3599|3600|3601) s ahead of the system$' "$W/out" || die "look, with a clock that is fast"
rm "$C/since_epoch"; clock; [ $rc = 0 ] && grep -q '^the clock has lost the time' "$W/out" || die "look, with a clock that does not know"
: > "$W/done"; clock buzz; [ $rc = 0 ] && did "busctl call org.ztos.ial /org/ztos/ial/Haptics org.ztos.ial.Haptics1 Play s long " || die "buzz"
touch "$W/wrong/no-motor"; clock buzz; [ $rc = 1 ] && grep -q 'knows of no motor' "$W/out" || die "buzz without a motor"
clock what; [ $rc = 2 ] && grep -q 'f62-clock start' "$W/out" || die "an unknown word"
ok "without a word it says how things are, and it can try the motor"
echo "CLOCK_OK ($n checks)"
