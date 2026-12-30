#!/bin/sh
# The battery's driver on the real phone, before ztOS there has it. It runs as root in ztOS and
# needs f62_battery.ko next to it, built for the kernel the phone runs. No partition is written:
# after a restart nothing of this is left.
#
#   sh on-phone-battery.sh look          load it to only look (nothing is written to the charger's
#                                        chip), print what it says and the chip's registers, unload
#                                        it. A few seconds
#   ... record [seconds]                 the same, but for ten minutes, with a line every 5 s in
#                                        battery.log here. It goes on by itself, so the cable can go
#                                        from the computer to a charger and back meanwhile
#   ... charge [seconds] [setting=...]   let it charge for three minutes: does the chip have what it
#                                        was told, and stop when the driver goes?
#   ... watchdog                         does the chip stop by itself when nobody gives it a sign of
#                                        life? Two minutes, straight after "charge"
#   ... off                              unload it
#
# The last line is BATTERY_<what>_OK, or BATTERY_<what>_FAILED and before it what was not right.
# For the rehearsal (test-system.py trial-battery): EXTRA, more settings for the driver; LONGEST,
# how long "watchdog" waits.
HERE=$(cd "$(dirname "$0")" && pwd)
P=/sys/module/f62_battery/parameters
WHAT=${1:-}
[ $# = 0 ] || shift
fails=0

expect() {	# expect <what> <test>...
	name=$1
	shift
	if "$@"; then echo "ok     $name"; else echo "FAIL   $name"; fails=$((fails + 1)); fi
}
between() { [ -n "$1" ] && [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; }
now() { sed -n "s/^$1=//p" $P/now; }
limit() { now limits | cut -d' ' -f"$1"; }	# 1 mA from the cable, 2 mA into the battery, 3 mV
chip() { echo $((0x$(sed -n "s/^charger $1 //p" $P/registers))); }
unload() { [ ! -e $P ] || rmmod f62_battery; }
load() {
	unload
	insmod "$HERE/f62_battery.ko" "$@" $EXTRA || { dmesg | tail -n 5; exit 1; }
}
line() {	# everything in one line; b1 to b5 and b7 are the charger's state
	echo "$(date +%T) $(sed 's/^text=.*//' $P/now | tr -s '\n' ' ')$(grep -o 'temperature=[0-9]*' /run/zguard/state)" \
		"$(sed -n 's/^charger \(b[1-57]\) /\1=/p; s/^usbc \(0[68a]\) /usbc\1=/p' $P/registers | tr '\n' ' ')"
}
sane() {
	mv=$(now mv)
	expect "the battery answers: $(now level) of 1000, $mv mV, $(now ma) mA" between "$mv" 3200 4450
	expect "how full it says it is fits this voltage" between "$(now level)" $(((mv - 3750) * 1000 / 900)) $(((mv - 3250) * 1000 / 600))
	expect "the current is one a phone can have" between "$(now ma)" -4000 3500
	expect "the battery's temperature: $(now battery) tenths of a degree" between "$(now battery)" 50 500
	expect "the charger's: $(now charger)" between "$(now charger)" 50 700
	expect "nothing failed" [ "$(now failures)" = 0 ]
}
is_off() { [ "$(($(chip b7) & 0x1f)) $(($(chip c0) & 0x7f))" = "4 15" ]; }
end() {
	what=$(echo "$WHAT" | tr a-z A-Z)
	[ $fails = 0 ] && echo "BATTERY_${what}_OK" || { echo "BATTERY_${what}_FAILED ($fails)"; exit 1; }
}

[ "$(id -u)" = 0 ] || { echo "it has to run as root"; exit 1; }
case $WHAT in
look)
	load charge=0
	sleep 4
	cat $P/now
	for part in charger usbc gauge gate adc; do
		echo "$part: $(sed -n "s/^$part \([^ ]*\) /\1=/p" $P/registers | tr '\n' ' ')"
	done
	sane
	expect "it is loaded to look only" [ "$(cat $P/charge)" = N ]
	unload
	expect "and gone again" [ ! -e /sys/class/power_supply/max170xx_battery ]
	;;
record)
	rm -f "$HERE/battery.log"
	systemd-run --quiet --collect --unit=battery-record --setenv=EXTRA="$EXTRA" sh "$HERE/${0##*/}" recording "${1:-600}" || exit 1
	echo "recording for ${1:-600} s in $HERE/battery.log"
	exit 0
	;;
recording)
	load charge=0 every_ms=4000
	left=$1
	while [ "$left" -gt 0 ] && [ -e $P/now ]; do
		line >> "$HERE/battery.log"
		sleep 5
		left=$((left - 5))
	done
	unload
	echo END >> "$HERE/battery.log"
	exit 0
	;;
charge)
	case ${1:-} in "" | *[!0-9]*) left=180 ;; *) left=$1; shift ;; esac
	load charge=1 "$@"
	while [ "$left" -gt 0 ]; do
		sleep $((left < 10 ? left : 10))
		left=$((left - 10))
		line
	done
	now text
	sane
	ma=$(limit 2) mv=$(limit 3) in=$(limit 1)
	expect "its watchdog is on" [ $(($(chip b7) & 0x10)) = 16 ]
	expect "it has the end voltage that was decided, $mv mV" [ $(($(chip bb) & 0x3f)) = $((mv > 4200 ? (mv - 4200) / 10 + 4 : (mv - 4000) / 50)) ]
	expect "and the currents, $ma mA into the battery and $in mA from the cable" \
		[ "$(($(chip b9) & 0x3f)) $(($(chip c0) & 0x7f))" = "$((ma / 50)) $((in / 25 - 1))" ]
	if [ "$(now why)" = 0 ]; then
		expect "it charges" between $(($(chip b4) & 15)) 0 3
		expect "no more goes in than allowed" between "$(now ma)" -4000 $((ma + 50))
		expect "nor more out of the cable: $(now cable_ma) mA" between "$(now cable_ma)" 0 $((in + 50))
	else
		expect "it does not charge" [ $(($(chip b7) & 15)) = 4 ]
	fi
	unload
	load charge=0
	expect "without the driver it is off, has no watchdog, and takes 400 mA for the phone" is_off
	unload
	;;
watchdog)
	load charge=0 every_ms=2000
	bus=
	for d in /sys/bus/i2c/devices/i2c-*; do
		case $(readlink -f "$d/of_node") in *@15d60000) bus=${d##*/i2c-} ;; esac
	done
	expect "\"charge\" has left it off, on bus ${bus:-?}" is_off
	[ -n "$bus" ] && [ $fails = 0 ] || { unload; end; }
	put() { i2cset -f -y "$bus" 0x69 "$1" "$2"; }
	off() { put 0xb7 $(($(chip b7) & 0xe0 | 4)); }
	trap 'off; exit 1' HUP INT TERM
	# a sign of life, then off and on again: so Samsung's driver wakes it after its watchdog
	put 0xbd $(($(chip bd) & 0xfc | 1))
	off
	# at most 500 mA and up to 4.15 V, less than the driver allows itself; on, with the watchdog
	put 0xb9 $(($(chip b9) & 0xc0 | 10))
	put 0xbb $(($(chip bb) & 0xc0 | 3))
	put 0xb7 $(($(chip b7) & 0xe0 | 0x15))
	s=0
	while [ $s -lt "${LONGEST:=130}" ] && [ $(($(chip b4) & 15)) != 11 ]; do
		[ $((s % 10)) != 0 ] || echo "$s s: state $(($(chip b4) & 15)), $(now ma_now) mA"
		sleep 1
		s=$((s + 1))
	done
	echo "$s s: state $(($(chip b4) & 15)), $(now ma_now) mA"
	expect "it stopped by itself, after $s s" between $s 15 $((LONGEST - 1))
	off
	expect "and is off again" is_off
	unload
	;;
off)
	unload
	;;
*)
	sed -n '6,17s/^# \{0,1\}//p' "$0"
	exit 2
	;;
esac
end
