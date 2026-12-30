#!/bin/sh
# The graphics chip and the screen's own driver on the real phone, before ztOS there uses them.
# It runs as root in ztOS, with gpu-test and page-test next to it; the drivers come with the start
# image (/run/zboot.graphics). No partition is written: after a restart nothing of this is left.
#
#   sh on-phone-graphics.sh look   who is the chip, and has it power? Its driver only reads that
#   ... chip                       it draws six pictures that nobody sees, and every point is
#                                  compared; how fast is it; and again after it was switched off
#   ... screen                     only if that is right: ztMETRO stops for half a minute, the screen
#                                  changes hands, pictures move over it, and ztMETRO comes back, now
#                                  drawn by the chip. It stays so until the next restart
#
# The last line is GRAPHICS_<what>_OK, or GRAPHICS_<what>_FAILED and before it what was not right.
# If the phone hangs, holding the buttons for ten seconds restarts it, and all is as before.
# For the rehearsal (test-system.py trial-graphics): ANY=any, the processor may draw instead.
HERE=$(cd "$(dirname "$0")" && pwd)
G=/run/zboot.graphics
D=/sys/module/f62_display/parameters
SCREEN=/sys/bus/platform/drivers/f62-display/19030000.display
WHAT=${1:-}
mark="graphics-try $(date +%s%N)"
fails=0

expect() {	# expect <what> <test>...
	name=$1
	shift
	if "$@"; then echo "ok     $name"; else echo "FAIL   $name"; fails=$((fails + 1)); return 1; fi
}
end() {
	what=$(echo "$WHAT" | tr a-z A-Z)
	[ $fails = 0 ] && echo "GRAPHICS_${what}_OK" || { echo "GRAPHICS_${what}_FAILED ($fails)"; exit 1; }
}
since() { dmesg | sed "1,/$mark/d"; }
no_fault() {	# in the kernel's log since the beginning
	! since | grep -E 'Unable to handle|Internal error|BUG:|WARNING:|Oops|sched timeout|panfrost.*(fault|powering up|timed out|Soft-stop)|f62-display.*(did not|could not)' | head -n 5 | cut -c1-170 | grep .
}
does() {	# does <seconds> <program> <words>...: it ends well. What it says is in $said
	said=$(timeout -s KILL "$@" 2>&1)
	rc=$?
	echo "$said" | sed 's/^/       /'
	return $rc
}
has() { [ -n "$1" ] && [ "$1" "$2" "$3" ]; }
now() { sed -n "s/^$1=//p" $D/now; }
heat() { grep -o 'temperature=[0-9]*' /run/zguard/state; }

chip_off() {
	for i in 1 2 3 4 5 6; do rmmod panfrost 2> /dev/null && break; sleep 0.5; done
	rmmod gpu_sched 2> /dev/null
	[ -z "$(ls /dev/dri/renderD* 2> /dev/null)" ]
}
chip_on() {
	chip_off > /dev/null
	insmod $G/gpu-sched.ko && insmod $G/panfrost.ko dry=0 && [ -e /dev/dri/renderD128 ]
}
chip() {	# is it right, how fast is it, and is it still right after a rest?
	if [ -z "$ANY" ]; then
		expect "its driver has started it" chip_on || { since | grep panfrost | cut -c1-170; return 1; }
	fi
	expect "all six pictures are right" does 20 "$HERE/gpu-test" chip $ANY || return 1
	does 30 "$HERE/gpu-test" speed 2 $ANY
	sleep 2	# it is switched off after 50 ms without work
	expect "and again after a rest" does 20 "$HERE/gpu-test" chip $ANY || return 1
	expect "no fault in the kernel's log" no_fault
}

[ "$(id -u)" = 0 ] || { echo "it has to run as root"; exit 1; }
case $WHAT in look | chip | screen) ;; *) sed -n '6,13s/^# \{0,1\}//p' "$0"; exit 2 ;; esac
echo "$mark" > /dev/kmsg
expect "the start image has the drivers" [ -e $G/panfrost.ko -a -e $G/f62_display.ko ] || end
expect "and knows the chip and the display" [ -e /sys/bus/platform/devices/19030000.display -a -n "$(ls -d /sys/bus/platform/devices/*.gpu 2> /dev/null)" ] || end
[ ! -e $SCREEN ] || { echo "the screen has its driver already"; end; exit; }

case $WHAT in
look)
	chip_off
	insmod $G/gpu-sched.ko && insmod $G/panfrost.ko	# without dry=0 it writes nothing, and stops there
	since | grep panfrost | sed 's/^\[[^]]*\] /       /' | cut -c1-200
	value() { since | sed -n "s/.*dry: .*$1 0x\([0-9a-f]*\).*/\1/p" | tail -n 1; }
	id=$(value GPU_ID)
	expect "it has power, and says who it is: ${id:-nothing}" [ -n "$id" ] || { chip_off; end; }
	expect "a Mali-G76, r$((0x$id >> 12 & 15))p$((0x$id >> 4 & 255))" [ $((0x$id >> 16)) = $((0x7211)) ]
	cores=$((0x$(value SHADER_PRESENT))) n=0
	while [ $cores -gt 0 ]; do n=$((n + (cores & 1))) cores=$((cores >> 1)); done
	expect "with $n cores" has $n -ge 1
	expect "no fault in the kernel's log" no_fault
	expect "its driver is gone again" chip_off
	;;
chip)
	heat
	chip
	heat
	expect "its driver is gone again" chip_off
	;;
screen)
	chip || { chip_off; echo "so the screen stays as it is"; end; }
	systemctl stop greetd
	insmod $G/drm_dma_helper.ko 2> /dev/null
	insmod $G/f62_display.ko
	if expect "the screen has its own driver" [ -e $SCREEN ]; then
		expect "300 pictures" does 20 "$HERE/page-test" flip=300 &&
			expect "60 a second" has "$(echo "$said" | sed -n 's/.*that is \([0-9]*\)\..*/\1/p')" -ge 59 &&
			expect "none later than 25 ms, or nearly" has "$(echo "$said" | sed -n 's/.*; \([0-9]*\) late$/\1/p')" -le 6
		expect "a picture to look at: the corners red, green, blue, yellow, a white line on both sides" does 20 "$HERE/page-test" picture sleep=6000
		expect "the screen goes off and on" does 20 "$HERE/page-test" off sleep=1500 on flip=60
		expect "the chip draws into the screen's pictures" does 20 "$HERE/gpu-test" screen $ANY || chip_off
		expect "the screen asked for every picture: lost $(now lost), unsent $(now unsent)" [ "$(now lost) $(now unsent)" = "0 0" ]
		expect "no fault in the kernel's log" no_fault
	else
		since | grep f62-display | cut -c1-170
		chip_off
	fi
	log=$(ls /home/*/.local/state/ztmetro.log | head -n 1)
	rm -f "$log"
	systemctl start greetd
	for i in $(seq "${PATIENCE:-40}"); do grep -qs 'splash removed' "$log" && break; sleep 1; done
	expect "ztMETRO is back" grep -qs 'splash removed' "$log"
	grep -E 'renderer: |first frame|backend/drm/backend.c' "$log" | sed 's/^/       /' | cut -c1-170
	[ -n "$ANY" ] || expect "drawn by the chip" grep -q 'renderer: .*Mali-G76' "$log"
	heat
	;;
esac
end
