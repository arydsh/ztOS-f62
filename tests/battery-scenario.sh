# What run-emulator.py --battery runs in the emulated phone during its start: the driver for
# the battery, as it is in the image, in every situation. battery-chip.c stands in for the
# chip, the battery, the cable and the temperature sensors, and says whether the battery ever
# got current when it must not ("harm", in ms). The driver looks three times a second here.
#
# As in speed-scenario.sh the results are written to the kernel's log in one piece. The last
# thing is an empty battery: the phone has to switch itself off.

S=/sys/module/i2c_exynos5/parameters
B=/sys/module/f62_battery/parameters
PS=/sys/class/power_supply
KO=/lib/modules/zboot/battery/f62_battery.ko

killall zthermal	# without sensors it would keep every task on the small cores
note() { echo "$*" >> /run/results; }
now() { for k in "$@"; do sed -n "s/^$k=//p" $B/now; done | xargs; }
is() { for v in "$@"; do echo "${v#*=}" > "$S/${v%%=*}"; done; }	# is <name>=<value>...: the world changes
begin() { insmod $KO cmgp=0x50200000 every_ms=100 "$@"; }
supply() { for f in "$@"; do cat "$PS/$f" 2>/dev/null || echo -; done | xargs; }
seen() { supply max170xx_battery/status max77705-charger/online max170xx_battery/health; }
wait_for() {	# wait_for <seconds> <command>...: how long it took in 0.1 s, or "never"
	n=$(($1 * 10)) i=0
	shift
	until "$@"; do
		i=$((i + 1))
		[ $i -lt $n ] || { echo never; return; }
		usleep 100000
	done
	echo $i
}
why() { [ "$(now why)" = "$1" ]; }
set_to() { [ "$(cat $S/settings)" = "$*" ]; }	# mode, watchdog, mA into the battery, end mV, mA from the cable
harm() { cat $S/harm; echo 0 > $S/harm; }
plug() { is cable=0; wait_for 3 why 1 > /dev/null; is "$@"; }
bites() { dmesg | grep -c 'watchdog has bitten'; }
# Whether this phone itself stands still for a second or more, as it does when the PC cannot keep up.
# What is timed here says nothing about the driver then.
stands_still() {
	read -r last rest < /proc/uptime
	last=${last%.*}${last#*.}	# in 0.01 s
	while usleep 100000; do
		read -r t rest < /proc/uptime
		t=${t%.*}${t#*.}
		[ $((t - last)) -lt 100 ] || echo "$((t - last))0 ms until ${t%??}.${t#${t%??}}" >> /run/still
		last=$t
	done
}
: > /run/still
stands_still &
flows() { [ "$(cut -d' ' -f2 $S/is)" -gt 0 ]; }	# into the battery
charges() { [ "$(now chip)" = 1 ]; }		# the driver knows
# the result of a change: what the driver says, what the chip was told, and the harm done until then
after() { sleep "$1"; echo "$(now why)|$(cat $S/settings)|$(seen)"; }

begin charge=1
note "no_bus_driver|$?|$(ls $PS | xargs)"
insmod /lib/modules/zboot/i2c-exynos5.ko
is bus_works=0
begin charge=1
note "no_chip|$?|$(ls $PS | xargs)"
is bus_works=1
note "nothing|$(ls $PS | xargs)|$(cat $S/writes)"

# --- only look: nothing may be written, whatever happens ---
is cable=1 level=612 load=300
begin
note "loaded|$?|$(ls $PS | xargs)"
sleep 1
note "look|$(now level cycles battery charger offer)|$(supply max170xx_battery/capacity max170xx_battery/temp max170xx_battery/cycle_count max170xx_battery/charge_now max77705-charger/temp)|$(seen)"
set -- $(cat $S/is)
note "right|$(($(now mv) - $1)) $(($(now ma) - $2)) $(($(now cable_ma) - $3))"
note "as_if|$(now why limits)|$(cat $S/settings)"
is sensor_battery=1057
note "as_if_hot|$(after 1)"
is sensor_battery=2098 cable=0
note "as_if_out|$(after 1)"
is cable=1 watchdog_ms=1	# as on the phone: S-Boot switches the watchdog on, and nobody gives it a sign of life
note "as_if_stopped|$(after 1)|$(now chip)"
rmmod f62_battery
note "only_looked|$(cat $S/writes)|$(cat $S/bad)|$(cat $S/settings)|$(ls $PS | xargs)"

# --- settings nobody should make ---
n=0
for s in end_mv=4390 end_mv=3990 most_ma=2150 most_in=1850 most_ma=0 every_ms=60000; do
	begin charge=1 $s 2> /dev/null || n=$((n + 1))
done
note "refused|$n|$(cat $S/writes)"

# --- charging, from there on: whatever it is that wakes the chip ---
is watchdog_ms=2500 cable=1
for w in 1 2 0; do
	is wakes=$w forget=2
	flows && note "wakes|$w|it had not stopped"
	b=$(bites)
	begin charge=1
	note "wakes|$w|$(wait_for 5 flows)|$(wait_for 5 charges)|$(after 0)|$(($(bites) - b))"
	rmmod f62_battery
done
is harm=0
begin charge=1
sleep 1
harm > /dev/null	# what the chip did before is not the driver's
note "computer|$(after 1)"
plug cable=3
note "charger|$(wait_for 5 set_to 5 1 1500 4270 1500)|$(after 0)"
is cable=0
note "unplugged|$(after 1)"
is cable=2
note "computer_that_charges|$(after 2)"
plug cable=4 usbc=3
note "usbc|$(after 2)"
plug cable=4 usbc=0
note "unknown|$(after 2)"
plug cable=3 cable_gives=700
wait_for 9 set_to 5 1 1500 4270 700 > /dev/null
note "weak|$(after 1)|$(now sags)"
is cable_gives=2000
note "weak_stays|$(after 1)"
plug cable=3
note "good_again|$(after 2)"
note "harm_so_far|$(harm)|$(cat $S/bad)"

# --- temperatures: 50, 45, 40, 0, 5, 7.5 and 25 degrees ---
is sensor_battery=1057
note "hot|$(after 1)|$(harm)"
is sensor_battery=1256
note "warm|$(after 2)|$(harm)"
is sensor_battery=1430
note "warm_over|$(after 1)"
is sensor_battery=3060
note "cold|$(after 1)|$(harm)"
is sensor_battery=2923
note "chilly|$(after 1)|$(harm)"
is sensor_battery=2098 sensor_charger=648
note "charger_hot|$(after 1)|$(harm)"
is sensor_charger=2074
note "well|$(after 1)"
is level=850
sleep 1
is sensor_battery=1256	# warm and above 4 V: waits
note "warm_and_high|$(after 1)|$(harm)"
is sensor_battery=2098 level=500
note "well_again|$(after 1)"

# --- sensors that do not work ---
for v in sensor_battery=4095 sensor_battery=0 sensor_charger=4095 adc_works=0 gate_off=1; do
	is $v
	note "blind|$v|$(after 1)|$(harm)"
	is sensor_battery=2098 sensor_charger=2074 adc_works=1 gate_off=0
	note "sees|$v|$(wait_for 5 why 0)"
done

# --- more than 5 V ---
is cable_mv=9000
note "nine_volts|$(after 1)|$(harm)"
is cable_mv=15000
note "fifteen_volts|$(after 1)|$(harm)"
plug cable_mv=5000 cable=3
sleep 2

# --- a chip that does not do as it is told ---
is forget=1
note "forgot|$(wait_for 3 set_to 5 1 1500 4270 1500)"
harm > /dev/null
is stuck=0xbb sensor_battery=1256	# the lower end voltage is not taken
note "stuck_voltage|$(after 1)|$(harm)|$(now text)"
is stuck=0 sensor_battery=2098
note "stuck_voltage_over|$(wait_for 5 set_to 5 1 1500 4270 1500)"
f=$(now failures) b=$(bites)
is stuck=0xb7 sensor_battery=1057	# charging cannot be switched off: the watchdog has to do it
sleep 4
note "stuck_mode|$(cat $S/settings)|$(now why chip)|$(set -- $(cat $S/is); echo $(($2 > 0)))|$(($(now failures) > f))|$(harm)"
is stuck=0 sensor_battery=2098
note "stuck_mode_over|$(wait_for 5 set_to 5 1 1500 4270 1500)"
sleep 1
note "kicked|$(cat $S/is | cut -d' ' -f2)|$(($(bites) - b))"
is bus_works=0	# no way to the chip at all
sleep 4
note "no_bus|$(now why)|$(seen)|$(cat $S/settings)|$(set -- $(cat $S/is); echo $(($2 > 0)))"
is bus_works=1
note "bus_back|$(wait_for 5 set_to 5 1 1500 4270 1500)|$(sleep 1; seen)"
sleep 3	# longer than the watchdog waits
note "still_kicked|$(($(bites) - b))|$(now why chip)"

# --- full, and again ---
harm > /dev/null
is level=870 faster=1800
note "full|$([ "$(wait_for 25 why 7)" = never ] && echo never)|$(cat $S/settings)|$(seen)|$(($(cat $S/level) / 10))"
is load=2500 cable_gives=100	# more than the cable gives
note "again|$([ "$(wait_for 25 why 0)" = never ] && echo never)|$(($(cat $S/level) / 10))"
is faster=1 load=300 level=500 cable_gives=2000
note "full_harm|$(harm)|$(cat $S/bad)"

# --- the driver goes: nothing is charged without it ---
harm > /dev/null
rmmod f62_battery
note "gone|$(cat $S/settings)|$(set -- $(cat $S/is); echo $(($2 > 0)))|$(ls $PS | xargs)"
is cable=0 cable=3
sleep 1
note "alone|$(cat $S/settings)|$(set -- $(cat $S/is); echo $(($2 > 0)))"
begin charge=1 end_mv=4380 most_in=1800 most_ma=2100
note "most|$(after 2)"
is sensor_battery=2525	# 15 degrees
note "most_cool|$(after 1)"
note "most_harm|$(harm)|$(cat $S/bad)"
registers=$(cat $B/registers)
note "registers|$(echo "$registers" | cut -d' ' -f1 | uniq -c | xargs)|$(echo "$registers" | sed -n 's/^charger b7 //p')|$(cat $S/bad)"
note "still|$(head -n 5 /run/still | xargs)"
note "end|$(dmesg | grep -cE 'Unable to handle|Internal error|BUG:|WARNING:|Oops')"
while read -r line; do echo "battery-test: $line" > /dev/kmsg; done < /run/results

# --- empty: it has to switch the phone off ---
echo "/bin/busybox poweroff -f" > /proc/sys/kernel/poweroff_cmd
is verbose=1 cable=0 load=400 level=0
echo "battery-test: END" > /dev/kmsg
sleep 20
echo "battery-test: STILL ON" > /dev/kmsg
