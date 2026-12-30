#!/bin/bash
# Test what decides about charging without a phone: the rules the driver follows, in every
# situation (charge-rules.c), and f62-battery, which loads it in the installed system. What
# the driver does with a chip is in run-emulator.py --battery.
#
#   test-charge.sh        (in WSL)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
n=0
ok() { n=$((n + 1)); echo "  ok: $*"; }
die() { echo "FAILED: $*" >&2; cat "$W/said" "$W/loaded" "$W/out" >&2 || true; exit 1; }

gcc -std=gnu11 -O2 -Wall -Wextra -Werror -fsanitize=undefined,address -I "$PORT/kernel/battery" -o "$W/charge-rules" "$PORT/tests/charge-rules.c"
"$W/charge-rules"

echo "f62-battery:"	# every absolute path it uses, below $W
for f in sbin/f62-battery lib/zboot/try.sh; do
	sed -E "s#/usr/local/lib/zboot/#$W/#; s#/usr/local/sbin/#$W/bin/#; s#(^|[^#[:alnum:]_.}/-])/(etc|run|var|proc|sys|dev)/#\1$W/\2/#g" "$PORT/ztos/samsung-f62/overlay/usr/local/$f" > "$W/${f##*/}"
	! sed 1d "$W/${f##*/}" | grep -v '^#' | grep -oE '(^|[^[:alnum:]_.}])/(etc|run|var|proc|sys|dev|usr)/' || die "a path is still the real one"
done
mkdir -p "$W/bin" "$W/etc/ztos"
cat > "$W/bin/insmod" <<-END
	#!/bin/sh
	[ ! -e "$W/insmod-fails" ] || exit 1
	echo "\$*" | sed 's#.*/##' >> "$W/loaded"
	mkdir -p "$W/sys/module/f62_battery/parameters"
END
chmod +x "$W/bin/insmod"
P=$W/sys/module/f62_battery/parameters K=$W/var/lib/zboot/battery
boot() {	# a new start of the phone; what is on its storage stays
	rm -rf "$W"/{sys,run,dev,insmod-fails}
	mkdir -p "$W"/{sys/module,run/zboot.battery,dev}
	touch "$W/run/zboot.battery/f62_battery.ko"
	: > "$W/loaded"
}
battery() {	# battery <verb>: its exit code in $rc
	rc=0
	: > "$W/dev/kmsg"
	PATH="$W/bin:$PATH" sh "$W/f62-battery" "$@" > "$W/out" 2>&1 || rc=$?
	cat "$W/dev/kmsg" > "$W/said"
}
loaded() { [ $rc = 0 ] && [ "$(cat "$W/loaded")" = "$1" ]; }

boot; battery start; loaded "" && grep -q "no $W/etc/ztos/f62-battery" "$W/said" || die "without a file that allows it"
ok "nothing is loaded without /etc/ztos/f62-battery"
cp "$PORT/ztos/samsung-f62/overlay/etc/ztos/f62-battery" "$W/etc/ztos/"
boot; battery start; loaded "f62_battery.ko charge=$(tail -n 1 "$W/etc/ztos/f62-battery" | grep -c '^charge')" || die "with the file of the image"
[ "$(cat "$K")" = "trying 1" ] || die "a usual start left $(cat "$K")"
battery good; [ $rc = 0 ] && [ ! -e "$K" ] || die "good left $(cat "$K")"
ok "with the image's own it is, and noted until the start went well"
for line in "level|f62_battery.ko charge=0" "charge|f62_battery.ko charge=1" "charge end_mv=4380 most_in=1800 most_ma=2100|f62_battery.ko charge=1 end_mv=4380 most_in=1800 most_ma=2100"; do
	printf '# charge\n%s\n' "${line%%|*}" > "$W/etc/ztos/f62-battery"
	boot; battery start; loaded "${line#*|}" || die "for '${line%%|*}'"
	battery good
done
ok "its one line decides, with what follows on it"
for line in "" "# charge" "chrage" "end_mv=4380 charge" "Charge"; do
	echo "$line" > "$W/etc/ztos/f62-battery"
	boot; battery start; [ $rc = 1 ] && [ ! -s "$W/loaded" ] && grep -q "says neither level nor charge" "$W/said" || die "for '$line'"
	battery good
done
ok "nothing is loaded for a line it does not understand"
echo charge > "$W/etc/ztos/f62-battery"
boot; battery start; loaded "f62_battery.ko charge=1" || die "one more start"
boot; battery start; loaded "" && [ "$(cat "$K")" = "failed 1" ] || die "after a start that did not last: $(cat "$K")"
boot; battery start; loaded "f62_battery.ko charge=1" && [ "$(cat "$K")" = "trying 2" ] || die "the one after that: $(cat "$K")"
battery good
ok "a start that did not last is followed by one without"
boot; touch "$W/insmod-fails"; battery start; [ $rc = 1 ] && grep -q 'the driver was not loaded' "$W/said" || die "insmod that fails: $rc"
battery good
ok "what does not work is reported"

says() { battery; [ $rc = 0 ] && diff - "$W/out" || die "$1"; }
boot; says "not loaded" <<< "not loaded: how full it is is not known, and nothing charges it from about a minute after the start on"
mkdir -p "$P"
state() { printf '%s\n' "$@" > "$P/now"; }
echo Y > "$P/charge"
state why=0 text=charging looks=9 failures=0 cable=1 level=611 mv=3912 ma=1455 cycles=412 battery=253 charger=310 "limits=1500 1500 4270"
says "charging" <<-END
	61.1 %, 3912 mV, 1455 mA into it, full charges so far: 4.1
	25 C, the charger 31 C
	charging, up to 1500 mA from the cable, 1500 mA into it, 4270 mV
END
state why=1 "text=no cable" looks=9 failures=2 cable=0 level=50 mv=3650 ma=-305 cycles=412 battery=-31 charger=20 "limits=475 550 4270"
says "on battery" <<-END
	5.0 %, 3650 mV, 305 mA out of it, full charges so far: 4.1
	-3 C, the charger 2 C
	no cable
	the charger did not do what it was told 2 times
END
echo N > "$P/charge"
state why=2 "text=not charging: the battery or its temperature cannot be read" looks=9 failures=0 cable=1 "limits=475 550 4270"
says "blind" <<-END
	the battery does not answer
	its temperature cannot be read
	nothing charges it
	this driver only looks. It would say: not charging: the battery or its temperature cannot be read
END
for chip in 1 11; do	# as on the phone within the first 80 seconds, and after that
	state why=0 text=charging looks=9 failures=0 cable=1 chip=$chip level=968 mv=4271 ma=-37 cycles=476 battery=267 charger=326 "limits=500 1500 4270"
	says "only looking, chip $chip" <<-END
		96.8 %, 4271 mV, 37 mA out of it, full charges so far: 4.7
		26 C, the charger 32 C
		$([ $chip = 11 ] && echo "nothing charges it" || echo "S-Boot's settings charge it, until about a minute after the start")
		this driver only looks. It would say: charging, up to 500 mA from the cable, 1500 mA into it, 4270 mV
	END
done
battery what; [ $rc = 2 ] && grep -q 'f62-battery start' "$W/out" || die "an unknown word"
ok "without a word it says how things are"
echo "CHARGE_OK ($n checks, and those of the rules)"
