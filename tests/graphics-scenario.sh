# What run-emulator.py --graphics runs in the emulated phone during its start: the drivers for
# the screen and the graphics chip, as they are in the image. display-chip.c, compiled into the
# screen's driver, stands in for the display controller and the panel and looks at every access.
# page-test.c is the program that shows pictures. Of the graphics chip there is nothing here:
# its driver has to see that and leave it alone.
#
# As in speed-scenario.sh the results are written to the kernel's log in one piece.

D=/sys/module/f62_display/parameters
G=/lib/modules/zboot/graphics

killall zthermal	# without sensors it would keep every task on the small cores
note() { echo "$*" >> /run/results; }
screens() { for c in /sys/class/drm/card*-*; do [ ! -e "$c" ] || echo "${c##*/}"; done | xargs; }
now() { for k in "$@"; do sed -n "s/^$k=//p" $D/now; done | xargs; }
chip() { for k in "$@"; do cat "$D/$k"; done | xargs; }
is() { for v in "$@"; do echo "${v#*=}" > "$D/${v%%=*}"; done; }	# is <name>=<value>...: the world changes
said() { dmesg | grep "$1" | tail -n 1 | sed 's/^\[[^]]*\] *//' | tr '|' '/'; }
pages() { ztouchtest "$@" 2>&1 | tail -n +2 | tr '\n' ';'; }
word() { devmem "$1" 32; }
L=/sys/class/backlight/f62-panel
light() { echo "$1" > $L/brightness; cat $D/panel; }

# --- a display that is not as the boot loader leaves it is left alone ---
note "before|$(screens)"
insmod $G/drm_dma_helper.ko
for s in 1 2 3 4 5 6; do
	insmod $G/f62_display.ko setup=$s 2> /dev/null
	note "refused|$s|$(screens)|$(chip writes bad)|$(said 'f62-display')"
	rmmod f62_display
done

# --- it takes over from simpledrm, and the kernel's text goes on ---
insmod $G/f62_display.ko
sleep 1
note "loaded|$(screens)|$(cat /sys/class/graphics/fb*/name | xargs)|$(chip bad)|$(now lost unsent)"
rmmod f62_display 2> /dev/null
note "stays|$?|$(screens)"
echo 0 > /sys/class/graphics/fbcon/cursor_blink
dmesg -n 1	# nothing of what the startup files say
sleep 1
n=$(now pictures)
sleep 1
note "rest|$(($(now pictures) - n))"
echo "a line of text" > /dev/tty0
sleep 1
note "text|$(($(now pictures) - n))"
dmesg -n 7

# --- pictures ---
ztouchtest flip=300 sleep=3000 > /run/flips &
sleep 1
is drawn=0
until grep -q late /run/flips; do usleep 200000; done
note "flips|$(tail -n +2 /run/flips | tr '\n' ';')|$(chip drawn bad)|$(now lost)|$(head -n 1 /run/flips)"
wait $!
note "slow|$(pages slow=60)"
is period=16500
note "fast_panel|$(pages flip=120)"
is period=16850
note "slow_panel|$(pages flip=120)"
is period=16667
note "same|$(pages same=30)"
note "wrong|$(pages wrong flip=5)|$(now foreign)|$(chip bad)"
ztouchtest picture sleep=4000 > /dev/null &
sleep 1
echo "graphics-test: PICTURE $(chip is)" > /dev/kmsg
wait $!

# --- its brightness ---
note "light|$(cat $L/type $L/scale $L/max_brightness $L/brightness $D/panel | xargs)|$(light 0)|$(light 255)|$(light 360)|$(light 511)|$(chip bad)"
ztouchtest flip=240 > /run/dimmed &
sleep 1
n=0
while [ $n -lt 40 ]; do n=$((n + 1)); echo $((n * 10)) > $L/brightness; done	# as fast as it can
wait $!
note "dimmed|$(tail -n +2 /run/dimmed | tr '\n' ';')|$(cat $D/panel)|$(chip bad)|$(now lost unsent)"

# --- the screen off and on: the panel sleeps, and has its brightness and its settings when it is on again ---
ztouchtest off sleep=2000 on flip=30 sleep=2000 > /run/off &
sleep 1
set -- $(chip is)
note "off|$5|$2 $3|$(word 0x$1) $(word $((0x$1 + 0x500000))) $(word $((0x$1 + 0x9e33fc)))|$(chip bad)|$(light 100)"
until grep -q late /run/off; do usleep 200000; done
note "on|$(chip is | cut -d' ' -f5)|$(tail -n +2 /run/off | tr '\n' ';')|$(now unsent)|$(chip bad)|$(cat $D/panel)"
wait $!
n=$(now sleeps)
note "again|$(pages off on off on off sleep=480 on off sleep=490 on off sleep=500 on off sleep=700 on flip=5)|$(($(now sleeps) - n))|$(cat $D/panel)|$(now lost unsent sleepless)|$(chip bad)"
is sleep=0
ztouchtest off sleep=2000 > /dev/null &
sleep 1
note "no_sleep|$(chip is | cut -d' ' -f5)|$(cat $D/panel)|$(chip bad)"
wait $!
is sleep=1 mute=1
note "mute|$(pages off sleep=700 on flip=5)|$(cat $D/panel)|$(now sleepless unsent)|$(chip sleep bad)|$(said 'call after its sleep')"
is mute=4	# it calls again when the second picture is to be shown
note "very_mute|$(pages off sleep=700 on flip=5)|$(cat $D/panel)|$(now sleepless unsent)|$(chip sleep bad)|$(said 'call after its sleep')"
note "no_more|$(pages off sleep=700 on flip=5)|$(cat $D/panel)|$(now sleepless)|$(chip is | cut -d' ' -f5)"
is sleep=1 deaf=1
note "deaf|$(pages off sleep=100 on flip=5)|$(now unsent)|$(chip bad)|$(said 'could not be told')"
is deaf=0 commands=0
ztouchtest off sleep=2000 > /dev/null &
sleep 1
set -- $(chip is)
note "no_commands|$5|$(word $((0x$1 + 0x500000)))|$(now unsent)"
wait $!
is commands=1

# --- a panel that does not call ---
is calls=0
note "silent|$(pages flip=10)|$(now lost)"
is calls=1
n=$(now lost)
note "calls_again|$(pages flip=60)|$(($(now lost) - n))|$(chip bad)"

# --- the graphics chip's driver, with nothing behind its registers ---
insmod $G/gpu-sched.ko
insmod $G/panfrost.ko
note "gpu_look|$(ls /dev/dri | grep -c render)|$(said 'dry: GPU_ID')"
rmmod panfrost
insmod $G/panfrost.ko dry=0
note "gpu_unknown|$(ls /dev/dri | grep -c render)|$(said 'GPU model')"
rmmod panfrost
rmmod gpu-sched
note "gpu_gone|$?|$(grep -cE '^(panfrost|gpu_sched) ' /proc/modules)"

echo "the last line of text" > /dev/tty0
sleep 1
note "end|$(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops')|$(chip bad)|$(now lost unsent)"
while read -r line; do echo "graphics-test: $line" > /dev/kmsg; done < /run/results
sleep 1
echo "graphics-test: TEXT $(chip is)" > /dev/kmsg
echo "graphics-test: END" > /dev/kmsg
sleep 1
reboot -f
