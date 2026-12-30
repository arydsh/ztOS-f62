# What run-emulator.py --memory runs in the emulated phone during its start: the driver for
# the speed of memory and buses, as it is in the image, in every situation. power-firmware.c
# stands in for the phone's power firmware, in the place of ztouchtest, and memory-callers.c
# for the drivers of the graphics chip and the storage, in that of the screen's driver. After it
# the driver for the parts that rest, which has rest-chip.c inside in the place of the chip.
#
# The results are written to the kernel log in one piece at the end, see speed-scenario.sh.
# The last thing is a restart.

C=/sys/devices/system/cpu/cpufreq
P=/sys/module/f62_cpufreq/parameters
M=/sys/module/f62_memory/parameters
D=/lib/modules/zboot
WHO=/sys/module/f62_display/parameters/say	# memory-callers.c: "0 1", the graphics chip begins

killall zthermal
note() { echo "$*" >> /run/results; }
word() { echo $(($(devmem $((0x50080000 + 4 * $1)) 32))); }	# the firmware's: 0 mode, 1 messages
mode() { devmem 0x50080000 32 "$1"; usleep 50000; }	# 0 normal, 1 no answer, 2 answers and does nothing, 3 answers to nobody
load() { insmod $D/memory/f62_memory.ko "$@"; }
now() { cat $M/now_khz; }
need() { echo "$*" > $M/need; }
quiet() { sleep 0.45; }	# until it has slowed down: that is two times 100 ms at most, and a few for the change
is_said() { dmesg | grep 'f62-memory.*memory-speed: ' | tail -n "${1:-1}" | head -n 1 | sed 's/.*memory-speed: //' | tr '|' '/'; }
cores() {	# cores <small> <middle> <big>: exactly these speeds
	for p in "0 $1" "4 $2" "6 $3"; do set -- $p; echo $2 > $C/policy$1/scaling_max_freq; done
}

(while :; do [ -e $P/limit_khz ] && echo 1950000 2400000 2080000 > $P/limit_khz; sleep 1; done) 2> /dev/null &
ztouchtest &
sleep 1
insmod $D/speed/exynos-mailbox.ko && insmod $D/speed/acpm-protocol.ko && insmod $D/speed/f62_cpufreq.ko send=1
for p in 0 4 6; do echo performance > $C/policy$p/scaling_governor; done
cores 442000 507000 520000

# --- only as if ---
n=$(word 1)
load
note "loaded|$?|$(cat $M/need)|$(now)|$(cat $M/least)|$(cat $M/send) $(cat $M/stopped)|$(is_said 4)|$(is_said 3)|$(is_said 2)"
insmod $D/graphics/f62_display.ko
quiet
need cable 0
echo 1 0 > $WHO	# the storage sleeps
quiet
note "as_if|$(now)|$(($(word 1) - n))|$(cat $M/changes)|$(cat $M/spent | sed -n 1p | cut -d= -f2 | cut -d' ' -f1 | sed 's/^[1-9].*/some/')"

# --- for real ---
echo 1 > $M/send
quiet
note "slowest|$(now)|$(cat $M/need)"

steps() {	# steps <policy> <speeds>...: the cores there at each of them, and what the memory does about it
	p=$1 line=
	shift
	for f; do
		echo $f > $C/policy$p/scaling_max_freq
		quiet
		set -- $(now)
		line="$line $f:$1:$2"
	done
	echo "$line"
}
note "big|$(steps 6 520000 819000 936000 1040000 1144000 1248000 1378000 1664000 1820000 1976000 2080000 520000)"
note "middle|$(steps 4 507000 962000 1066000 1404000 1508000 1690000 1794000 2106000 2210000 2400000 507000)"
note "small|$(steps 0 442000 1300000 1456000 1586000 1742000 1846000 1950000 442000)"
quiet
note "down_again|$(now)"

for w in "graphics 1" "graphics 0" "storage 1" "storage 0" "cable 1" "cable 0"; do
	need $w
	at_once=$(now)
	quiet
	line="$line $(echo $w | tr ' ' '='):$(echo $at_once | tr ' ' '/'):$(now | tr ' ' '/')"
done
note "needs|$line"
echo 0 1 > $WHO
one=$(now)
echo 1 1 > $WHO
two=$(now)
echo 0 0 > $WHO
quiet
three=$(now)
echo 1 0 > $WHO
quiet
echo 7 1 > $WHO	# nobody
note "drivers|$one|$two|$three|$(now)"

echo 676000,0,0 > $M/least
quiet
some=$(now)
echo 99999999,99999999,99999999 > $M/least
most=$(now)
refused=0
for t in "1 2 3" "1,2" "a,b,c" "" "1,2,3,4"; do echo "$t" > $M/least 2> /dev/null || refused=$((refused + 1)); done
for t in "graphics" "graphics 2" "nobody 1" "graphics 1 1" ""; do echo "$t" > $M/need 2> /dev/null || refused=$((refused + 1)); done
echo 421000,200000,534000 > $M/least
quiet
note "least|$some|$most|$refused|$(now)"

# somebody who begins and ends all the time does not make it go up and down as often
n=$(word 1)
for i in 1 2 3 4 5 6 7 8 9 10; do need graphics 1; need graphics 0; usleep 40000; done
between=$(now)
quiet
note "to_and_fro|$between|$(($(word 1) - n))|$(now)"

# the cores change all the time, and so does everything else
(for i in $(seq 40); do echo 2080000 > $C/policy6/scaling_max_freq; usleep 30000; echo 520000 > $C/policy6/scaling_max_freq; usleep 90000; done) &
one=$!
(for i in $(seq 40); do echo 0 1 > $WHO; usleep 20000; echo 0 0 > $WHO; usleep 60000; echo 1 1 > $WHO; usleep 30000; echo 1 0 > $WHO; usleep 50000; done) &
two=$!
(for i in $(seq 40); do echo 2400000 > $C/policy4/scaling_max_freq; usleep 50000; echo 507000 > $C/policy4/scaling_max_freq; usleep 70000; done) &
wait $one $two $!
quiet
note "all_together|$(now)|$(cat $M/stopped)|$(cat $M/slowest_us)"

# --- a firmware that does not do as it is told ---
n=$(word 1)
mode 2
need graphics 1
sleep 1
note "deaf|$(cat $M/stopped)|$(($(word 1) - n))|$(now)|$(is_said 1)"
need graphics 0
mode 0
quiet
note "stays|$(now)|$(($(word 1) - n))"
echo 0 > $M/send
echo 1 > $M/send
need graphics 1
one=$(now)
need graphics 0
quiet
note "after_deaf|$one|$(now)|$(cat $M/stopped)"
n=$(word 1)
mode 1
need graphics 1
sleep 1.2
note "mute|$(cat $M/stopped)|$(($(word 1) - n))"
need graphics 0
mode 0
sleep 0.3
echo 0 > $M/send
echo 1 > $M/send
quiet
note "after_mute|$(now)|$(cat $M/stopped)"

# --- without control of the cores, and without this driver ---
rmmod f62_cpufreq
quiet
note "no_control|$(now)|$(cat $M/need)"
insmod $D/speed/f62_cpufreq.ko send=1
for p in 0 4 6; do echo performance > $C/policy$p/scaling_governor; done
cores 442000 507000 520000
quiet
note "control|$(now)"
echo 0 > $M/send
one=$(now)
echo 1 > $M/send
quiet
two=$(now)
rmmod f62_display
rmmod f62_memory
note "unloaded|$?|$one|$two|$(($(devmem 0x500a1028 32) & 15)) $(($(devmem 0x500a1824 32) & 15)) $(($(devmem 0x500a100c 32) & 15))"
echo 2080000 > $C/policy6/scaling_max_freq	# nobody listens any more
insmod $D/graphics/f62_display.ko
echo 1 1 > $WHO
note "nobody_there|$?|$(cat $C/policy6/scaling_cur_freq)"
rmmod f62_display
rmmod f62_cpufreq
rmmod acpm-protocol

refuse() {	# refuse <name> <address> <value>: with that in the table or the clocks the driver must not start
	ztouchtest setup
	devmem $2 32 $3
	n=$(word 1)
	insmod $D/speed/acpm-protocol.ko
	load send=1
	note "refuse|$1|$(cat $M/now_khz 2> /dev/null | wc -l)|$(($(word 1) - n))|$(is_said 2)"	# the last one is Linux's: "failed"
	rmmod f62_memory
	rmmod acpm-protocol
}
refuse no_volts 0x500291ac 0		# the memory's first level
refuse other_clock 0x500a1824 3		# a divider that belongs to no speed
refuse just_changing 0x500a1028 0x10000
refuse pll_off 0x500a0120 0x011f0410
refuse too_many 0x50029000 0x03200a00	# 32 registers
refuse far_list 0x50029010 0xfff00000
refuse no_rate 0x5002922c 0x00010000	# a PLL's list with one rate
refuse all_alike 0x50029018 0x05000501	# no registers at all: nothing to tell the buses' speeds apart
refuse buses_start 0x50029020 0x00000004	# starts below the limits

# --- the parts of the chip that rest ---
R=/sys/module/f62_rest/parameters
A="npu1 npu0 dsps dspm vra2 isplp isphq isppre iva mfc g2d" G="buses memories clocks cores display graphics"
rests() { echo "$(sed -n 's/^\([a-z]*\) \([0-9]*\) of .*/\2/p' $R/rest | xargs)|$(sed -n 's/ off$//p' $R/rest | xargs)|$(cat $R/bad)"; }
wants() { echo "$1" > $R/rest 2> /dev/null; echo $?; }
why() { dmesg | grep 'f62_rest: ' | tail -n 2 | head -n 1 | sed 's/.*f62_rest: //'; }
insmod $D/rest/f62_rest.ko
note "rest_nothing|$?|$(rests)|$(sed -n 's/.* of //p' $R/rest | xargs)|$(sed -n 's/ on$//p' $R/rest | xargs)"
note "rest_order|$(wants npu0) $(wants dspm) $(wants isplp)|$(rests)"
note "rest_settings|$(wants "$G")|$(rests)"
note "rest_all|$(wants "$(echo $A | tr ' ' ',')")|$(rests)"
note "rest_again|$(wants "$G $A")|$(rests)"
note "rest_back|$(wants -npu1) $(wants "-npu0 -npu1")|$(rests)"
note "rest_new|$(wants buses)|$(rests)"
note "rest_undone|$(wants "-buses,-memories,-clocks,-cores,-display,-graphics")|$(rests)"
note "rest_refused|$(for n in dpu g3d what -what - "$(seq 200 | xargs)"; do wants "$n"; done | xargs)|$(wants "")|$(wants what,vts)|$(rests)"
echo $((0x1900)) > $R/stuck
note "rest_stuck|$(wants aud)|$(why)|$(rests)"
echo 0 > $R/stuck
note "rest_unstuck|$(wants aud) $(wants "-aud -vts")|$(rests)"
echo $((0x2a80)) > $R/says_no
note "rest_secure|$(wants vts)|$(why)|$(rests)"
echo $((0x13020104)) > $R/refuses
note "rest_not_taken|$(wants buses)|$(why)|$(rests)"
rmmod f62_rest
insmod $D/rest/f62_rest.ko rest=buses,npu0,npu1,what,npu0,g2d
note "rest_start|$?|$(rests)"
rmmod f62_rest

ztouchtest setup
insmod $D/speed/acpm-protocol.ko
insmod $D/speed/f62_cpufreq.ko send=1
for p in 0 4 6; do echo performance > $C/policy$p/scaling_governor; done
cores 442000 507000 520000
load send=1 least=546000,200000,333000
need cable 0
need storage 0
quiet
note "end|$(now)|$(cat $M/stopped)|$(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops|too long')"
while read -r line; do echo "memory-test: $line" > /dev/kmsg; done < /run/results
cores 1950000 2400000 2080000	# as if ztOS had lifted that, as it is on the phone
echo "memory-test: END" > /dev/kmsg
sleep 1
reboot -f
