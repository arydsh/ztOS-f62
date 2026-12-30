#!/bin/bash
# Test f62-speed, which loads the drivers for the processor's speed in the installed
# system: when it does, and above all when it does not (try.sh, which f62-battery uses as
# well). Its places are made here, and insmod only writes down what it was asked for.
#
#   test-speed.sh        (in WSL)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
n=0
ok() { n=$((n + 1)); echo "  ok: $*"; }
die() { echo "FAILED: $*" >&2; cat "$W/said" "$W/loaded" >&2 || true; exit 1; }

# every absolute path it uses, below $W
for f in sbin/f62-speed lib/zboot/try.sh; do
	sed -E "s#/usr/local/lib/zboot/#$W/#; s#/usr/local/sbin/#$W/bin/#; s#(^|[^#[:alnum:]_.}/-])/(etc|run|var|proc|sys|dev)/#\1$W/\2/#g" "$PORT/ztos/samsung-f62/overlay/usr/local/$f" > "$W/${f##*/}"
	! sed 1d "$W/${f##*/}" | grep -v '^#' | grep -oE '(^|[^[:alnum:]_.}])/(etc|run|var|proc|sys|dev|usr)/' || die "a path is still the real one"
done
mkdir -p "$W/bin"
cat > "$W/bin/insmod" <<-END
	#!/bin/sh
	[ ! -e "$W/insmod-fails" ] || exit 1
	echo "\$*" | sed 's#.*/##' >> "$W/loaded"
	m=\$(basename "\$1" .ko | tr - _)
	mkdir -p "$W/sys/module/\$m"
	[ \$m != f62_cpufreq ] || mkdir -p "$W/sys/module/\$m/parameters"
	[ \$m != f62_cpufreq ] || [ -e "$W/driver-fails" ] || mkdir -p "$W/sys/devices/system/cpu/cpufreq/policy6"
END
chmod +x "$W/bin/insmod"
K=$W/var/lib/zboot/speed
boot() {	# a new start of the phone; what is on its storage stays
	rm -rf "$W"/{sys,run,proc,dev,insmod-fails,driver-fails}
	mkdir -p "$W"/{etc/ztos,sys/module,run/zboot.speed,proc/sys/kernel,dev}
	touch "$W"/run/zboot.speed/{exynos-mailbox,acpm-protocol,f62_cpufreq}.ko
	echo 1024 > "$W/proc/sys/kernel/sched_util_clamp_min_rt_default"
	: > "$W/loaded"
}
speed() {	# speed <verb>: its exit code in $rc; what it says is appended, as the kernel's log does
	rc=0
	: > "$W/dev/kmsg"
	PATH="$W/bin:$PATH" sh "$W/f62-speed" "$@" > "$W/out" 2>&1 || rc=$?
	cat "$W/dev/kmsg" > "$W/said"
}
on() { [ $rc = 0 ] && [ "$(tr '\n' ' ' < "$W/loaded")" = "exynos-mailbox.ko acpm-protocol.ko f62_cpufreq.ko send=1 " ]; }
off() { [ $rc = 0 ] && [ ! -s "$W/loaded" ]; }

boot; speed start; off && grep -q "no $W/etc/ztos/f62-speed" "$W/said" && [ ! -e "$K" ] || die "without a file that allows it"
ok "nothing is loaded without /etc/ztos/f62-speed"
echo "1950 2400 2080" > "$W/etc/ztos/f62-speed"
boot; rm -r "$W/run/zboot.speed"; speed start; off && grep -q 'no drivers' "$W/said" && [ ! -e "$K" ] || die "a boot image without the drivers"
ok "nor with a boot image that has no drivers"
boot; speed start; on && grep -q 'on, up to 1950 2400 2080 MHz' "$W/said" || die "a usual start"
[ "$(cat "$K")" = "trying 1" ] && [ "$(cat "$W/proc/sys/kernel/sched_util_clamp_min_rt_default")" = 0 ] || die "a usual start left $(cat "$K")"
ok "otherwise all three are, in their order"
speed start; on && [ "$(cat "$K")" = "trying 1" ] || die "told to start once more it made $(cat "$K") of it"
ok "told so again it does nothing"
speed good; [ $rc = 0 ] && [ ! -e "$K" ] || die "good left $(cat "$K")"
ok "after two minutes, or switching off, the note about it is gone"

boot; speed start; on || die "the next start"
for i in 1 2 3; do	# from here on each start with the drivers crashes
	boot; speed start; off && [ "$(cat "$K")" = "failed $i" ] || die "after $i crashes: $(cat "$K")"
	speed good; [ "$(cat "$K")" = "failed $i" ] || die "a good start without the drivers wiped the note"
	[ $i = 3 ] || { boot; speed start; on && [ "$(cat "$K")" = "trying $((i + 1))" ] || die "after $i crashes and one start without: $(cat "$K")"; }
done
ok "a start that did not last is followed by one without, up to three times"
for i in 1 2; do boot; speed start; off && grep -q 'until .* is removed' "$W/said" && [ "$(cat "$K")" = "failed 3" ] || die "after three crashes: $(cat "$K")"; done
rm "$K"; boot; speed start; on || die "after the note was removed"
ok "then they stay off until the note is removed"
speed good
for bad in "" "x" "trying" "failed" "failed x" "failed 99" "trying 0"; do
	echo -n "$bad" > "$K"; boot; speed start
	[ $rc = 0 ] && [[ "$(cat "$K")" =~ ^(trying|failed)\ [0-9]$ ]] || die "a note '$bad' became '$(cat "$K")'"
	rm "$K"
done
ok "seven damaged notes do no harm"
boot; touch "$W/insmod-fails"; speed start; [ $rc = 1 ] && grep -q 'exynos-mailbox.ko was not loaded' "$W/said" || die "insmod that fails: $rc"; speed good
boot; touch "$W/driver-fails"; speed start; [ $rc = 1 ] && grep -q 'the driver did not start' "$W/said" || die "a driver that does not start: $rc"; speed good
ok "what does not work is reported"
rm -rf "$W/var"; : > "$W/var"; boot; speed start; [ $rc = 1 ] && [ ! -s "$W/loaded" ] || die "it loaded them without being able to note it"; rm "$W/var"
ok "no drivers if it cannot note that it tries"

boot; speed; grep -q "not loaded: the processor runs at S-Boot's speeds" "$W/out" || die "look, without the driver: $(cat "$W/out")"
mkdir -p "$W/sys/module/f62_cpufreq/parameters" "$W/run/zguard"
cd "$W/sys/module/f62_cpufreq/parameters"
echo 1053000 2400666 0 > now_khz; echo 1950000 2400000 2080000 > limit_khz; echo Y > send; echo N > stopped; echo 900 > slowest_us
echo "temperature=41 state=normal highest=52 allowed=1950/2400/2080" > "$W/run/zguard/state"
cd /
speed; diff - "$W/out" <<-END || die "look, with the driver"
	small cores: 1053 MHz, may run at 1950 MHz
	middle cores: 2400 MHz, may run at 2400 MHz
	big cores: switched off, may run at 2080 MHz
	the slowest change took 900 us; temperature=41 state=normal highest=52 allowed=1950/2400/2080
END
echo Y > "$W/sys/module/f62_cpufreq/parameters/stopped"; speed; grep -q 'nothing is changed: send=Y stopped=Y' "$W/out" || die "look, with a driver that gave up"
speed what; [ $rc = 2 ] && grep -q 'f62-speed start' "$W/out" || die "an unknown word"
ok "without a word it says how things are"
echo "SPEED_OK ($n checks)"
