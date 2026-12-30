# What run-emulator.py --speed runs in the emulated phone during its start: the drivers for
# the processor's speed, as they are in the image, in every situation. power-firmware.c
# stands in for the phone's power firmware. The test puts it in the place of ztouchtest.
#
# Only the last 16 KB of the kernel log can be read from outside, so the results are
# written there in one piece at the end. The messages to the firmware are read from its
# memory. The last thing is a restart: the speeds it leaves behind are looked at as well.

C=/sys/devices/system/cpu/cpufreq
P=/sys/module/f62_cpufreq/parameters
D=/lib/modules/zboot/speed
TOP="1950000 2400000 2080000"

killall zthermal	# without sensors it would keep every task on the small cores
note() { echo "$*" >> /run/results; }
word() { echo $(($(devmem $((0x50080000 + 4 * $1)) 32))); }	# the firmware's: 0 mode, 1 messages, 2 beats, 3 doorbells
mode() { devmem 0x50080000 32 "$1"; usleep 50000; }	# 0 normal, 1 no answer, 2 answers and does nothing, 3 answers to nobody
each() { for p in 0 4 6; do cat $C/policy$p/$1 2>/dev/null || echo -; done | xargs; }
both() { echo "$(each scaling_cur_freq)|$(cat $P/now_khz)"; }	# what Linux believes, what the PLLs say
governor() { for p in 0 4 6; do echo $1 > $C/policy$p/scaling_governor; done; usleep 200000; }
load() { insmod $D/f62_cpufreq.ko "$@"; }

# the heat guard: twice a second it allows what is in /run/allowed
: > /run/allowed
(while :; do [ -s /run/allowed ] && [ -e $P/limit_khz ] && cat /run/allowed > $P/limit_khz; usleep 500000; done) 2> /dev/null &
allow() { echo "$*" > /run/allowed; echo "$*" > $P/limit_khz; usleep 200000; }
silent() { : > /run/allowed; }

pll() { v=$(($(devmem $1 32))); echo $((26000 * (v >> 16 & 1023) / ((v >> 8 & 63) << (v & 7)))); }
plls() { [ $(($(devmem 0x50051008 32) & 1)) = 1 ] && s=0x50050100 || s=0x50050160; echo "$(pll $s) $(pll 0x50060120) $(pll 0x50070120)"; }	# without the driver

toggle() {	# toggle <times>: ask for the lowest and the highest speed of the big cores in turn
	for i in $(seq $1); do
		echo 520000 > $C/policy6/scaling_max_freq
		usleep 150000
		echo 2080000 > $C/policy6/scaling_max_freq
		usleep 150000
	done
}
again() { echo 0 > $P/send; echo 1 > $P/send; usleep 200000; }

note "before|$(ls $C 2> /dev/null | xargs)"
RT=/proc/sys/kernel/sched_util_clamp_min_rt_default	# f62-speed does this in the system: see there
note "real_time|$(cat $RT)"
echo 0 > $RT
ztouchtest &
sleep 1
note "firmware|$(word 2)"

# --- only as if ---
insmod $D/exynos-mailbox.ko && insmod $D/acpm-protocol.ko && load
note "loaded|$?|$(each related_cpus)|$(cat $P/now_khz)|$(cat $P/limit_khz)|$(cat $P/send) $(cat $P/stopped)|$(word 1)"
note "speeds|$(each scaling_available_frequencies)"
governor performance
note "no_guard|$(both)|$(word 1)"
allow $TOP
note "as_if|$(both)|$(word 1)"

# --- for real ---
echo 1 > $P/send
usleep 300000
note "real|$(both)|$(word 1)"
sleep 4
note "renewed|$(both)"
silent
sleep 5
note "silent|$(both)|$(cat $P/limit_khz)|$(dmesg | grep -c 'no word from the heat guard')"
allow 806000 845000 819000
note "lower|$(both)"
silent
sleep 4
note "silent_low|$(both)"	# below S-Boot's speeds nothing changes
refused=0
for t in "1 2" "a b c" "1 2 3 4" "" "1,2,3" "-5 -5 -5"; do
	echo "$t" > $P/limit_khz 2> /dev/null || refused=$((refused + 1))
done
note "nonsense|$refused|$(both)"
allow 0 0 0
note "lowest|$(both)|$(cat $P/limit_khz)"
allow 99999999 99999999 99999999
note "highest|$(both)|$(cat $P/limit_khz)"

steps=0 wrong=
for p in 0 4 6; do
	for f in $(cat $C/policy$p/scaling_available_frequencies); do
		echo $f > $C/policy$p/scaling_max_freq
		for i in $(seq 40); do
			set -- $(cat $P/now_khz)
			case $p in 0) now=$1 ;; 4) now=$2 ;; 6) now=$3 ;; esac
			[ $((now / 1000)) = $((f / 1000)) ] && break
			usleep 25000
		done
		[ $((now / 1000)) = $((f / 1000)) ] || wrong="$wrong $p:$f:$now"
		steps=$((steps + 1))
	done
done
note "every_speed|$steps|$wrong|$(both)"

governor schedutil
taskset 40 tail -f /run/allowed > /dev/null &	# looks once a second: where nothing runs at all the speed stays
now_and_then=$!
sleep 3
idle=$(cat $C/policy6/scaling_cur_freq)
taskset 40 sh -c 'while :; do :; done' &
busy=$!
sleep 2
load=$(cat $C/policy6/scaling_cur_freq)
kill $busy
sleep 3
note "schedutil|$idle|$load|$(cat $C/policy6/scaling_cur_freq)"
kill $now_and_then
governor performance

# --- the big cores switched off and on ---
echo 0 > /sys/devices/system/cpu/cpu6/online	# the first of them alone
echo 0 > $P/send
allow 1456000 2400000 1040000
as_if=$(cat $P/now_khz)
echo 1 > $P/send
usleep 200000
note "one_off|$as_if|$(both)|$(each affected_cpus)"
echo 0 > /sys/devices/system/cpu/cpu7/online
again
allow 1456000 1404000 1040000
note "big_off|$(cat $P/now_khz)|$(each affected_cpus)"
echo 1 > /sys/devices/system/cpu/cpu6/online
echo 1 > /sys/devices/system/cpu/cpu7/online
usleep 500000
note "big_on|$(both)|$(each affected_cpus)"
allow $TOP

# --- a firmware that does not do as it is told ---
n=$(word 1)
mode 2
toggle 8
note "deaf|$(cat $P/stopped)|$(($(word 1) - n))|$(cat $C/policy6/cpuinfo_cur_freq)|$(cat $P/now_khz)"
mode 0
again
echo 1040000 > $C/policy6/scaling_max_freq
usleep 200000
note "after_deaf|$(cat $P/stopped)|$(both)"
echo 2080000 > $C/policy6/scaling_max_freq
usleep 200000

n=$(word 1)
mode 1
toggle 8
note "mute|$(cat $P/stopped)|$(($(word 1) - n))|$(cat $C/policy6/cpuinfo_cur_freq)|$(cat $P/now_khz)"
mode 0
usleep 300000
note "late|$(($(word 1) - n))|$(cat $P/now_khz)"	# what was in the queue is still done
again
note "after_mute|$(cat $P/stopped)|$(both)"
toggle 2
note "still_good|$(cat $P/stopped)|$(both)|$(cat $P/slowest_us)"

mode 3
n=$(word 1)
toggle 8
note "confused|$(cat $P/stopped)|$(($(word 1) - n))"
mode 0

# --- unloaded, and a firmware whose memory is not as expected ---
again
before=$(plls)
rmmod f62_cpufreq
note "unloaded|$?|$(ls $C | xargs)|$before|$(plls)"
rmmod acpm-protocol
refuse() {	# refuse <name> <address> <value>: with that in its memory the driver must not start
	ztouchtest setup
	devmem $2 32 $3
	n=$(word 1)
	insmod $D/acpm-protocol.ko
	load send=1
	note "refuse|$1|$(ls -d $C/policy* 2> /dev/null | wc -l)|$(($(word 1) - n))|$(dmesg | grep 'dvfs: error' | tail -n 1 | sed 's/.*dvfs: //')"
	rmmod f62_cpufreq
	rmmod acpm-protocol
}
refuse no_volts 0x5002954c 0
refuse no_top 0x50029334 1949000
refuse far_table 0x50029074 0xfffc
refuse high_start 0x50029068 3
refuse pll_off 0x50070120 0
refuse odd_speed 0x50070120 0xa0a10310

ztouchtest setup
insmod $D/acpm-protocol.ko
load send=1
governor performance
allow $TOP
note "end|$(both)|$(cat $P/stopped)|$(word 3)|$(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops')"

# --- the power chip: its clock, and the vibration motor ---
Q=/sys/module/f62_powerchip/parameters
R=/sys/class/rtc/rtc0
chip() { devmem 0x50080018 32 "$1"; }	# 0 normal, 1 no answer, 2 does nothing, 3 says no
reg() { printf '%02x\n' $(($(devmem $((0x50090000 + 1024 * $1 + 4 * $2)) 32))); }	# reg <part> <register>
put() { devmem $((0x50090000 + 1024 * $1 + 4 * $2)) 32 "$3"; }
clock() { insmod $D/../clock/f62_powerchip.ko "$@"; }
is() { cat $R/since_epoch 2> /dev/null || echo none; }
said() { dmesg | grep 'f62-powerchip.*power-chip: ' | tail -n "$1" | head -n 1 | sed 's/.*power-chip: //' | tr '|' '/'; }
date -s 2000-01-01 > /dev/null
put 1 0x60 0xf0	# the motor runs, at another voltage
clock
note "chip|$?|$(said 1)|$(cat $R/name)|$(($(is) - $(date +%s)))|$(($(date +%s) - 1798616296 - $(cut -d. -f1 /proc/uptime)))|$(reg 1 0x60)"
note "set|$(ztouchtest clock=1803441906 wait=2100)|$(($(is) - 1803441908))|$(for i in 5 6 7 8 9 10 11; do reg 2 $i; done | xargs)"
rmmod f62_powerchip
put 2 0 0
put 2 3 0x03
clock
note "lost|$(is)|$(said 4)|$(ztouchtest clock=1767225599)|$(($(is) - 1767225599))|$(reg 2 0) $(reg 2 3) $(reg 2 8)"
chip 2
note "not_taken|$(for i in 1 2 3 4; do ztouchtest clock=1803441906; done | cut -d' ' -f2- | tr '\n' ',')|$(said 1)"
chip 3
note "says_no|$(is)|$(said 1)"
chip 1
note "chip_mute|$(is)|$(said 1)"
chip 0
sleep 1
note "again|$(($(is) - $(date +%s) < 9999999999))|$(cat $Q/faults)"
rmmod f62_powerchip
clock
word 7 > /run/before_motor
ztouchtest buzz=14,38 wait=300 buzz=180,100 wait=600 buzz=7,28 wait=60 buzz=7,28 wait=60 buzz=7,28 wait=300 buzz=20,100 wait=30 buzz=20,100 wait=300
note "motor|$(cat $Q/pulses)|$(reg 1 0x60)"
ztouchtest buzz=9000,50 wait=6000
note "too_long|$(cat $Q/pulses)|$(reg 1 0x60)"
ztouchtest buzz=9000,50 wait=300	# the program ends
usleep 300000
note "ends|$(cat $Q/pulses)|$(reg 1 0x60)"
ztouchtest buzz=400,50 wait=1500 &
usleep 200000
chip 3
usleep 900000
still=$(reg 1 0x60)
chip 0
wait $!
note "stuck|$still|$(reg 1 0x60)|$(said 1)"
ztouchtest buzz=3000,50 wait=1000 &
usleep 300000
running=$(reg 1 0x60)
rmmod f62_powerchip
note "removed|$running|$(reg 1 0x60)|$(ls /sys/class/rtc | wc -l)"
wait $!
put 0 0 0x12
chip 1
clock 2> /dev/null
note "no_chip|$(ls /sys/class/rtc | wc -l)|$(said 2)"
chip 0
rmmod f62_powerchip
note "chip_end|$(cat /run/before_motor)|$(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops')"
while read -r line; do echo "speed-test: $line" > /dev/kmsg; done < /run/results
echo "speed-test: END" > /dev/kmsg
sleep 1
reboot -f
