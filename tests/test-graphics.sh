#!/bin/bash
# Test f62-graphics, which decides at each start whether the graphics chip draws: what it
# loads and in which order, and above all that the old way is still there when something is
# wrong. Its places are made here; insmod, rmmod and gpu-test only do as if. (What the
# drivers do is in run-emulator.py --graphics, a chip that hangs in test-system.py graphics.)
#
#   test-graphics.sh        (in WSL)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
n=0
ok() { n=$((n + 1)); echo "  ok: $*"; }
die() { echo "FAILED: $*" >&2; tail -n 20 "$W/said" "$W/done" "$W/out" >&2 || true; exit 1; }

# every absolute path it uses, below $W, its patience shorter, and a log that keeps what it is told
for f in sbin/f62-graphics lib/zboot/try.sh; do
	sed -E "s#/usr/local/lib/zboot/#$W/#; s#/usr/local/sbin/#$W/bin/#; s#(^|[^#[:alnum:]_.}/-])/(etc|run|var|proc|sys|dev)/#\1$W/\2/#g; s/within 12 /within 3 /; s/KILL 10 /KILL 1 /; s/sleep 0.5/sleep 0.1/; s#> $W/dev/kmsg#>&#" \
		"$PORT/ztos/samsung-f62/overlay/usr/local/$f" > "$W/${f##*/}"
	! sed 1d "$W/${f##*/}" | grep -v '^#' | grep -oE '(^|[^[:alnum:]_.}])/(etc|run|var|proc|sys|dev|usr)/' || die "a path is still the real one"
done
grep -q 'within 3 .*KILL 1 ' "$W/f62-graphics" || die "its patience is not where this test looks for it"
mkdir -p "$W/bin"
# what is wrong is a file in $W/wrong
cat > "$W/bin/insmod" <<-END
	#!/bin/sh
	echo "\$*" | sed 's#.*/##' >> "$W/done"
	m=\$(basename "\$1" .ko)
	[ ! -e "$W/wrong/insmod-\$m" ] || exit 1
	case \$m in
	panfrost)
		[ ! -e "$W/wrong/chip-unknown" ] || exit 0
		for d in card1 renderD128; do
			touch "$W/dev/dri/\$d"
			mkdir -p "$W/sys/class/drm/\$d/device" "$W/sys/bus/platform/drivers/panfrost"
			ln -sfn "$W/sys/bus/platform/drivers/panfrost" "$W/sys/class/drm/\$d/device/driver"
		done ;;
	f62_display)
		[ ! -e "$W/wrong/screen-unknown" ] || exit 0
		mkdir -p "$W/sys/module/f62_display/parameters" "$W/sys/bus/platform/drivers/f62-display/19030000.display"
		[ -e "$W/wrong/no-light" ] || { mkdir -p "$W/sys/class/backlight/f62-panel"; echo 360 > "$W/sys/class/backlight/f62-panel/brightness"; echo 511 > "$W/sys/class/backlight/f62-panel/max_brightness"; } ;;
	esac
END
cat > "$W/bin/rmmod" <<-END
	#!/bin/sh
	[ ! -e "$W/wrong/stays" ] || { echo "rmmod: in use" >&2; exit 1; }
	echo "-\$1" >> "$W/done"
	[ "\$1" != panfrost ] || rm -rf "$W"/dev/dri/card1 "$W"/dev/dri/renderD128 "$W"/sys/class/drm/card1 "$W"/sys/class/drm/renderD128
END
cat > "$W/gpu-test" <<-END
	#!/bin/sh
	echo "test \$1" >> "$W/done"
	[ ! -e "$W/wrong/hangs-\$1" ] || exec sleep 5
	[ -e "$W/dev/dri/renderD128" ] || { echo "STOP: no driver for the graphics chip"; exit 1; }
	[ ! -e "$W/wrong/draws-\$1" ] || { echo "Mali-G76"; echo "STOP: picture 1 has 7 wrong points"; exit 1; }
	echo "Mali-G76 (Panfrost): 6 pictures right"
END
cat > "$W/stuck" <<-END
	#!/bin/sh
	exec sleep 5
END
chmod +x "$W"/bin/* "$W/gpu-test" "$W/stuck"
K=$W/var/lib/zboot/graphics
boot() {	# boot [what is wrong]...: a new start of the phone; what is on its storage stays
	rm -rf "$W"/{sys,run,dev,wrong,bin/timeout}
	mkdir -p "$W"/{etc/ztos,sys/module,run/zboot.graphics,dev/dri,wrong} "$W/sys/class/drm/card0/device"
	touch "$W"/run/zboot.graphics/{gpu-sched,panfrost,drm_dma_helper,f62_display}.ko "$W/dev/dri/card0"
	ln -s "$W/sys/bus/platform/drivers/simple-framebuffer" "$W/sys/class/drm/card0/device/driver"
	: > "$W/done"
	for f in "$@"; do touch "$W/wrong/$f"; done
}
graphics() {	# graphics <verb>: its exit code in $rc
	rc=0
	: > "$W/dev/kmsg"
	PATH="$W/bin:$PATH" sh "$W/f62-graphics" "$@" > "$W/out" 2>&1 || rc=$?
	cat "$W/dev/kmsg" > "$W/said"
}
did() { [ "$(tr '\n' ' ' < "$W/done")" = "$1 " ]; }
nodes() { [ "$(ls "$W/dev/dri" | xargs)" = "$1" ]; }
says() { grep -q "$1" "$W/said"; }
says_config() { printf '# on\n%s\n' "$1" > "$W/etc/ztos/f62-graphics"; }
all="gpu-sched.ko panfrost.ko dry=0 test chip drm_dma_helper.ko f62_display.ko test screen"

boot; graphics start; [ $rc = 0 ] && [ ! -s "$W/done" ] && says "no $W/etc/ztos/f62-graphics" && [ ! -e "$K" ] || die "without a file that allows it"
says_config off; graphics start; [ $rc = 0 ] && [ ! -s "$W/done" ] && says off && [ ! -e "$K" ] || die "off"
ok "nothing is loaded without /etc/ztos/f62-graphics, nor when it says off"
for line in "" "# on" "yes" "On" "commands=0 on"; do
	says_config "$line"; boot; graphics start
	[ $rc = 1 ] && [ ! -s "$W/done" ] && says "neither on nor screen nor off" && [ ! -e "$K" ] || die "for '$line': $rc"
done
ok "nor when it says anything else, and that is a fault"
cp "$PORT/ztos/samsung-f62/overlay/etc/ztos/f62-graphics" "$W/etc/ztos/"
boot; rm -r "$W/run/zboot.graphics"; graphics start; [ $rc = 0 ] && [ ! -s "$W/done" ] && says 'no drivers' && [ ! -e "$K" ] || die "a boot image without the drivers"
ok "nor with a boot image that has no drivers"
boot; graphics start; [ $rc = 0 ] && did "$all" && says ': on$' && nodes "card0 card1 renderD128" && [ -e "$W/run/ztos-panel-bl" ] || die "a usual start"
[ "$(cat "$K")" = "trying 1" ] || die "a usual start left $(cat "$K")"
graphics good; [ $rc = 0 ] && [ ! -e "$K" ] || die "good left $(cat "$K")"
ok "with the image's own the chip is tried, then the screen changes hands, then the chip draws into its pictures"
says_config "on commands=0"; boot; graphics start; [ $rc = 0 ] && did "${all/f62_display.ko/f62_display.ko commands=0}" || die "with more words"; graphics good
says_config screen; boot; graphics start; [ $rc = 0 ] && did "drm_dma_helper.ko f62_display.ko" && says 'the processor draws' && [ -e "$W/run/ztos-panel-bl" ] || die "screen"; graphics good
ok "what follows goes to the screen's driver, and with \"screen\" the chip is left out"
boot no-light; graphics start; [ $rc = 0 ] && [ ! -e "$W/run/ztos-panel-bl" ] || die "a screen whose brightness cannot be set"; graphics good
ok "ztOS is told that the brightness can be set, but only when it can"

says_config on
tried="gpu-sched.ko panfrost.ko dry=0 test chip"
away() { [ $rc = 1 ] && did "$1" && nodes card0 && says "$2" && says 'the processor goes on drawing' && [ ! -e "$K" ] || die "$3"; }
boot insmod-panfrost; graphics start; away "gpu-sched.ko panfrost.ko dry=0 -panfrost -gpu_sched" 'panfrost was not loaded' "a driver that is not loaded"
boot chip-unknown; graphics start; away "$tried -panfrost -gpu_sched" 'STOP: no driver for the graphics chip' "a chip its driver does not know"
boot draws-chip; graphics start; away "$tried -panfrost -gpu_sched" 'STOP: picture 1 has 7 wrong points' "wrong pictures"
ok "a chip that is not there or draws wrongly: away with its driver, the screen is not touched, and the next start may try again"
boot hangs-chip; graphics start; away "$tried -panfrost -gpu_sched" 'chip: it did not come back in 10 s' "a chip that hangs"
boot hangs-chip; cp "$W/stuck" "$W/bin/timeout"; s=$SECONDS; graphics start
[ $((SECONDS - s)) -le 5 ] || die "a program that cannot be killed held it up for $((SECONDS - s)) s"
away "gpu-sched.ko panfrost.ko dry=0 -panfrost -gpu_sched" 'chip: it did not come back in 10 s' "a program that cannot be killed"
ok "one that hangs, even if its program cannot be killed: the same, and the start goes on"
: > "$W/done"; graphics start	# once more: what is left of the first try ends meanwhile, and well
away "gpu-sched.ko panfrost.ko dry=0 -panfrost -gpu_sched" 'chip: it did not come back in 10 s' "the end of an earlier try was taken for its own"
ok "a late end of an earlier try does not count"
boot draws-chip stays; graphics start; [ $rc = 1 ] && did "$tried" && nodes card0 && says 'its door is taken away' && [ "$(cat "$K")" = "trying 1" ] || die "a driver that cannot be unloaded"; graphics good
ok "a driver that cannot be unloaded: the chip can no longer be opened, the screen can"
boot screen-unknown; graphics start; away "gpu-sched.ko panfrost.ko dry=0 test chip drm_dma_helper.ko f62_display.ko -panfrost -gpu_sched" 'the screen stays as S-Boot left it' "a screen its driver does not know"
boot insmod-f62_display; graphics start; away "gpu-sched.ko panfrost.ko dry=0 test chip drm_dma_helper.ko f62_display.ko -panfrost -gpu_sched" 'f62_display was not loaded' "a screen's driver that is not loaded"
ok "a screen its driver does not want: the chip is not used either"
boot draws-screen; graphics start; [ $rc = 1 ] && did "$all -panfrost -gpu_sched" && nodes card0 && [ -e "$W/run/ztos-panel-bl" ] && says 'has its driver, but the processor draws' && [ "$(cat "$K")" = "trying 1" ] || die "wrong pictures for the screen"; graphics good
ok "a chip that cannot draw into the screen's pictures: the processor does"

boot; graphics start; [ $rc = 0 ] || die "a good start"
boot; graphics start; [ $rc = 0 ] && [ ! -s "$W/done" ] && says 'this one goes without' && [ "$(cat "$K")" = "failed 1" ] || die "after a crash"
rm "$K"
ok "after a start that did not last the next one goes without"

boot; graphics; grep -qx 'the processor draws' "$W/out" && grep -q 'one picture S-Boot set up' "$W/out" || die "look, without the drivers"
boot draws-chip; graphics start; graphics; grep -q 'processor draws, because of the graphics chip: picture 1 has 7 wrong points' "$W/out" || die "look, with a chip that draws wrongly"; graphics good
boot; graphics start
printf 'pictures=1234\nafter=970 20 8 2\npauses=9\nlost=0\nunsent=0\nforeign=3\nsleeps=12\nsleepless=0\n' > "$W/sys/module/f62_display/parameters/now"
echo Y > "$W/sys/module/f62_display/parameters/sleep"
graphics; diff - "$W/out" <<-END || die "look, with both"
	the graphics chip draws. At the start: Mali-G76 (Panfrost): 6 pictures right
	1234 pictures so far. Of those that followed closely on another, 97 % were there 1/60 s later, 2 % 2/60
	brightness 360 of 511
	the panel slept 12 times
END
printf 'pictures=0\nafter=0 0 0 0\npauses=0\nlost=4\nunsent=1\nforeign=0\nsleeps=5\nsleepless=3\n' > "$W/sys/module/f62_display/parameters/now"
echo N > "$W/sys/module/f62_display/parameters/sleep"
graphics; grep -q '^0 pictures so far' "$W/out" && grep -q 'did not ask for 4 pictures in time, and did not take 1 commands' "$W/out" || die "look, with a silent screen"
grep -qx 'the panel slept 5 times, and did not wake up at once 3 times; it is only switched off now' "$W/out" || die "look, with a panel that did not wake up"
rm "$W/sys/module/f62_display/parameters/sleep"; graphics; ! grep -q 'slept' "$W/out" && [ $rc = 0 ] || die "look, with a boot image from before"
graphics what; [ $rc = 2 ] && grep -q 'f62-graphics start' "$W/out" || die "an unknown word"
ok "without a word it says how things are"
echo "GRAPHICS_OK ($n checks)"
