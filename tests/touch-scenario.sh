# What run-emulator.py --touch runs in the emulated phone once it has started:
# every way ztouch can go. fake-power.sh, which comes before this, stands in for
# the registers and the power chip, touch-chip.c for the touchscreen and its bus.
#
# Only the last 16 KB of the kernel log can be read from outside, so the results
# are written there in one piece at the end.

PARAM=/sys/module/i2c_exynos5/parameters
TOUCH_BUS=/sys/bus/platform/devices/104b0000.i2c
MUIC_BUS=/sys/bus/platform/devices/15d60000.i2c
RESULTS=/run/results

note() { echo "$*" >> $RESULTS; }
reg() { echo $(($2)) > "$SIM/$(($1))"; }
chip() { echo $(($1)) > "$SIM/chip.88"; echo $(($2)) > "$SIM/chip.89"; supplied; }
driver() { [ -e "$1/driver" ] && echo yes || echo no; }

try() {	# try <name> <command>...: how it ends, what it asked the power chip, its last line
	name=$1
	shift
	: > "$SIM/log"
	"$@" > /run/out 2>&1
	rc=$?
	{ echo "--- $name"; cat /run/out; } >> /run/all
	note "$name|$rc|$(grep -c '^m 0' "$SIM/log")|$(grep -c '^m 2' "$SIM/log")|$(cat "$SIM/chip.88") $(cat "$SIM/chip.89")|$(driver "$(ls -d /sys/bus/i2c/devices/*-0048 2>/dev/null)")|$(tail -n 1 /run/out)"
}

# the registers as S-Boot leaves them on the S10, whose clocks give 200 MHz
fake_start
reg 0x1a2401a0 0xa1900d10
reg 0x1a2418e4 1
reg 0x1a2410bc 1
reg 0x1a2418a8 1
reg 0x104001e0 0x10
reg 0x10430028 0x11111111
reg 0x1043002c 0x22222222
reg 0x104b00c4 1

# on the phone muic() in pre-usb.sh does this; here it finds no USB switch
insmod /lib/modules/zboot/i2c-exynos5.ko
note "held|$(cat $TOUCH_BUS/driver_override)|$(driver $TOUCH_BUS)|$(driver $MUIC_BUS)"

reg 0x1a2420bc 0x100000
try top_gate_off ztouch look
note "unread|$(awk '$1 == "r" && $2 >= 272629760 && $2 < 273678336' "$SIM/log" | wc -l)"	# 0x104.....
reg 0x1a2420bc 0
reg 0x104020a0 0x100000
try gate_off ztouch look
reg 0x104020a0 0x200000
reg 0x1a2418a8 0
try clock_fast ztouch look
reg 0x1a2418a8 1
note "still_held|$(cat $TOUCH_BUS/driver_override)|$(driver $TOUCH_BUS)|$(grep -c '^w' "$SIM/log")"

try look_silent ztouch look
note "pins|$(printf '0x%x 0x%x 0x%x 0x%x 0x%x' $(cat "$SIM/$((0x1042101c))" "$SIM/$((0x10430020))" "$SIM/$((0x10430028))" "$SIM/$((0x1043002c))" "$SIM/$((0x104b00c4))"))"
note "written|$(sed -n 's/^w \([0-9]*\) .*/\1/p' "$SIM/log" | sort -u | while read -r a; do printf '0x%x ' "$a"; done)"
try not_started ztouch test 5
try on ztouch on
note "autoprobe|$(cat /sys/bus/i2c/drivers_autoprobe)"

# One finger in the wrong square, which must not count. Then two, corner to corner,
# through the first four squares in their order, and one for the middle.
ztouch test 40 > /run/test.out 2>&1 &
program=$!
i=0
until echo "0 1 3489 3652" > $PARAM/touch; do
	i=$((i + 1))
	[ $i -lt 100 ] || break
	sleep 0.1
done 2> /dev/null
echo "0 3 3489 3652" > $PARAM/touch
echo "0 1 607 444" > $PARAM/touch
echo "1 1 3489 444" > $PARAM/touch
i=1
while [ $i -le 24 ]; do
	echo "0 2 $((607 + 2882 * i / 24)) $((444 + 3208 * i / 24))" > $PARAM/touch
	echo "1 2 $((3489 - 2882 * i / 24)) $((444 + 3208 * i / 24))" > $PARAM/touch
	i=$((i + 1))
done
echo "0 3 3489 3652" > $PARAM/touch
echo "1 3 607 3652" > $PARAM/touch
echo "0 1 2048 2048" > $PARAM/touch
echo "0 3 2048 2048" > $PARAM/touch
echo "touch-test: STROKES" > /dev/kmsg
wait $program
note "test|$?|$(tr '\n' ';' < /run/test.out)"

try on_twice ztouch on
try off ztouch off
try on_again ztouch on
echo "$(basename "$(ls -d /sys/bus/i2c/devices/*-0048)")" > /sys/bus/i2c/drivers/s6sy761/unbind
try restart ztouch on
note "restarted|$(grep -c 'restarting the chip' /run/out)"
try off2 ztouch off
echo 16 > $PARAM/state
try boot_loader ztouch on
echo 32 > $PARAM/state
try off3 ztouch off
echo 1 > $PARAM/deaf
try second_start ztouch on
try off4 ztouch off
echo 99 > $PARAM/deaf
try never ztouch on
echo 0 > $PARAM/deaf
# the phone was really off before: the power chip has forgotten one of the voltages
chip 0x2c 0x3c
try cold ztouch on
try off_cold ztouch off
chip 0x2c 0xfc
try volts ztouch on
# the bootloader left both on, and the chip has long been running
chip 0xec 0xf0
sleep 0.3
try left_on ztouch on
try off5 ztouch off
note "faults|$(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops|Call trace')|$(dmesg | grep -c 'touch-chip: command')"

while read -r l; do echo "touch-test: $l" > /dev/kmsg; done < $RESULTS
echo "touch-test: END" > /dev/kmsg
