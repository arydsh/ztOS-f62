#!/bin/bash
# Run zpower against a simulated power processor and power chip (fake-power.sh)
# and look at every message and every memory access. Needs no phone and no root.
#
#   tests/test-power.sh
#
# SH picks the shell that runs zpower (dash).
HERE=$(cd "$(dirname "$0")/.." && pwd)
ALL=$(mktemp -d)
trap 'rm -rf "$ALL"' EXIT
export HERE
fails=0

say() { printf '%-6s %s\n' "$1" "$2"; [ "$1" = ok ] || fails=$((fails + 1)); }

phone() {	# phone <name>: a new simulated phone in $SIM
	export SIM=$ALL/$1
	( . "$HERE/tests/fake-power.sh"; fake_start )
	sed -e "s#> /dev/kmsg#>> $SIM/kmsg#" -e "s#/run/#$SIM/#g" "$HERE/initramfs/zpower.sh" > "$SIM/zpower"
}
chip() { echo $(($2)) > "$SIM/chip.$(($1))"; }				# chip <register> <value>
sram() { echo $(($2)) > "$SIM/$((0x02039000 + $1))"; }			# sram <offset> <value>
entry() { sram $((0x7400 + 72 * 3 + $1)) "$2"; }			# a word of the channel's entry

zpower() {	# zpower <command>: as on the phone; its words in out, its end in rc
	"${SH:-dash}" -c 'usleep() { :; }; . "$HERE/tests/fake-power.sh"; set -- '"$1"'; . "$SIM/zpower"' "$SIM/zpower" >> "$SIM/out" 2>&1
	echo $? > "$SIM/rc"
}
inside() {	# inside <commands>: run them after everything in zpower but its last part
	sed -i '/^# --- commands ---/,$d' "$SIM/zpower"
	"${SH:-dash}" -c 'usleep() { :; }; . "$HERE/tests/fake-power.sh"; . "$SIM/zpower"; '"$1" >> "$SIM/out" 2>&1
	echo $? > "$SIM/rc"
}

want() {	# want <name> <end> <0x58> <0x59> <messages> <words in the output> <what this shows>
	SIM=$ALL/$1
	local rc a b m motor
	rc=$(cat "$SIM/rc") a=$(printf 0x%02x "$(cat "$SIM/chip.88")") b=$(printf 0x%02x "$(cat "$SIM/chip.89")")
	motor=$(printf 0x%02x "$(cat "$SIM/chip.96")")
	m=$(sed -n 's/^m //p' "$SIM/log" | sed -e 's/^0 \(0x..\) .*/r\1/' -e 's/^2 \(0x..\) \(0x..\) 0xc0$/w\1=\2/' -e 's/^2 \(0x..\) \(0x..\) 0x3f$/v\1=\2/' | tr '\n' ' ')
	if [ "$rc" = "$2" ] && [ "$a $b $motor" = "$3 $4 0x3c" ] && { [ "$5" = - ] || [ "$m" = "$5" ]; } && grep -qF -- "$6" "$SIM/out"; then
		say ok "$7"
	else
		say FAIL "$1: end $rc, 0x58 $a, 0x59 $b, motor $motor, messages '$m': $(tail -n 3 "$SIM/out")"
	fi
}

R="r0x58 r0x59 "
# --- each phone in its own folder, all at the same time -------------------------------
phone table; zpower table &
phone read; zpower read &
phone on; zpower on &
phone on_already; chip 0x58 0xec; chip 0x59 0xf0; zpower on &
phone half_on; chip 0x58 0xec; zpower on &
phone other_mode; chip 0x58 0xac; chip 0x59 0x70; zpower on &
phone cold; chip 0x59 0x3c; zpower on &
phone cold_off; chip 0x59 0x3c; { zpower on; : > "$SIM/log"; zpower off; } &
phone cold_read; chip 0x59 0x3c; zpower read &
phone volts_58; chip 0x58 0x2d; zpower on &
phone volts_both; chip 0x58 0x00; chip 0x59 0x3f; zpower on &
phone half_cold; chip 0x58 0xec; chip 0x59 0x3c; zpower on &
phone on_other_59; chip 0x58 0x2d; chip 0x59 0xfc; zpower on &
phone on_other_58; chip 0x58 0x6d; chip 0x59 0x3c; zpower on &
phone volts_error; chip 0x59 0x3c; : > "$SIM/error.89"; zpower on &
phone volts_ignored; chip 0x59 0x3c; : > "$SIM/ignored.89"; zpower on &
phone volts_shifted; chip 0x59 0x3c; : > "$SIM/shifted.89"; zpower on &
phone volts_dies; chip 0x59 0x3c; echo 3 > "$SIM/dead"; zpower on &
phone error_59; : > "$SIM/error.89"; zpower on &
phone error_58; : > "$SIM/error.88"; zpower on &
phone ignored; : > "$SIM/ignored.88"; zpower on &
phone shifted; : > "$SIM/shifted.89"; zpower on &
phone dead; echo 0 > "$SIM/dead"; zpower on &
phone dies; echo 3 > "$SIM/dead"; zpower on &
phone off_after; { zpower on; : > "$SIM/log"; zpower off; } &
phone off_twice; { zpower on; zpower off; : > "$SIM/log"; zpower off; } &
phone off_not_ours; chip 0x58 0xec; chip 0x59 0xf0; { zpower on; : > "$SIM/log"; zpower off; } &
phone off_half; chip 0x58 0xec; { zpower on; : > "$SIM/log"; zpower off; } &
phone usage; zpower motor &
phone busy; mkdir "$SIM/zpower.lock"; zpower on &
phone two_rounds; { for i in 1 2 3; do zpower on; zpower off; done; } &
# an answer that was left in the queue says 0x58 is on, for every number there is
phone stale
for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14; do sram $((0x8300 + 16 * i)) $((i << 16 | 0x158)); sram $((0x8304 + 16 * i)) $((0xec00)); done
sram 0x8008 0; sram 0x800c 15; zpower read &
wait

# --- damaged tables: nothing may be written anywhere -----------------------------------
phone t_none; sram 0x7008 0; zpower on &
phone t_ones; sram 0x7008 0xffffffff; sram 0x7018 0xffffffff; zpower on &
phone t_many; sram 0x7018 40; zpower on &
phone t_missing; entry 0 77; zpower on &
phone t_low; entry 16 0x100; zpower on &
phone t_high; entry 48 0x30000; zpower on &
phone t_odd; entry 20 0x8005; zpower on &
phone t_reach; entry 24 0x2ff80; zpower on &
phone t_len; entry 52 1; zpower on &
phone t_long; entry 52 100000; zpower on &
phone t_size; entry 56 15; zpower on &
phone p_in; sram 0x800c 16; zpower on &
phone p_in2; sram 0x8008 99; zpower on &
wait
phone p_out; sram 0x8004 16; zpower on &

# --- requests that must never leave the phone's side --------------------------------------
phone motor_on; inside 'ask 2 0x60 0xc0 0xc0' &
phone motor_read; inside 'ask 0 0x60 0 0' &
phone motor_look; inside 'look 0x60' &
phone volts; inside 'ask 2 0x58 0x2d 0x3f' &
phone volts_high; inside 'ask 2 0x59 0x3c 0x3f' &
phone volts_swapped; inside 'ask 2 0x58 0x30 0x3f' &
phone volts_motor; inside 'ask 2 0x60 0x30 0x3f' &
phone set_motor; inside 'set_volts 0x60' &
phone all_bits; inside 'ask 2 0x58 0xec 0xff' &
phone plain_write; inside 'ask 1 0x58 0xec 0' &
phone odd_mode; inside 'ask 2 0x59 0x80 0xc0' &
phone sneaky; inside 'ask 2 "0x58 0xc0" 0xc0 ""' &
phone sneaky2; inside 'ask "2 0x58" 0xc0 0xc0' &
phone far_write; inside 'swr 0x2fffd 1' &
phone low_read; inside 'srd 0' &
wait

echo "== normal use"
want table 0 0x2c 0x30 "" "number 2 is entry 3: 16 messages of 16 bytes" "table: finds the queue, sends nothing"
want read 0 0x2c 0x30 "$R" "LDO20M, tsp_avdd 3.0 V: 0x59 = 0x30: off (mode 0)" "read: two questions, nothing changed"
want on 0 0xec 0xf0 "${R}w0x58=0xc0 r0x58 w0x59=0xc0 r0x59 " "0x59 = 0xf0: on (mode 3)" "on: 1.8 V first, then 3.0 V, each read back"
want on_already 0 0xec 0xf0 "$R" "both are on already" "on already: nothing is switched"
want half_on 0 0xec 0xf0 "${R}w0x59=0xc0 r0x59 " "on (mode 3)" "only 1.8 V on: only the other is switched"
want other_mode 0 0xac 0x70 "$R" "0x59 = 0x70: on (mode 1)" "on in another mode: left as it is"
want off_after 0 0x2c 0x30 "w0x59=0x00 r0x59 w0x58=0x00 r0x58 " "off (mode 0)" "off: the other way round"
want off_twice 0 0x2c 0x30 "" "off (mode 0)" "off a second time: nothing left to do"
want off_not_ours 0 0xec 0xf0 "" "both are on already" "off: what the bootloader switched on stays on"
want off_half 0 0xec 0x30 "w0x59=0x00 r0x59 " "off (mode 0)" "off: only what zpower itself switched on"
want two_rounds 0 0x2c 0x30 - "off (mode 0)" "three times on and off, around the end of the queue"
want stale 0 0x2c 0x30 "$R" "0x58 = 0x2c: off" "old answers in the queue are not believed"

for t in off_twice off_not_ours; do
	[ ! -s "$ALL/$t/log" ] && say ok "$t: does not even read" || say FAIL "$t: $(head -n 2 "$ALL/$t/log")"
done

echo "== a phone that is different, or fails"
V59="v0x59=0x30 r0x59 " V58="v0x58=0x2c r0x58 " ON="w0x58=0xc0 r0x58 w0x59=0xc0 r0x59 "
want cold 0 0xec 0xf0 "$R$V59$ON" "voltage setting 60 instead of Samsung's 48" "after a real power-off: Samsung's voltage first, read back, then on"
want cold_off 0 0x2c 0x30 "w0x59=0x00 r0x59 w0x58=0x00 r0x58 " "off (mode 0)" "and off again, the voltage stays Samsung's"
want cold_read 0 0x2c 0x3c "$R" "voltage setting 60 instead of Samsung's 48" "read: says so, and changes nothing"
want volts_58 0 0xec 0xf0 "$R$V58$ON" "voltage setting 45 instead of Samsung's 44" "the 1.8 V supply off with another voltage: the same"
want volts_both 0 0xec 0xf0 "$R$V58$V59$ON" "voltage setting 63 instead of Samsung's 48" "both: neither is on before both voltages are right"
want half_cold 0 0xec 0xf0 "$R${V59}w0x59=0xc0 r0x59 " "on (mode 3)" "1.8 V on, the other off with another voltage: only that one is touched"
want on_other_59 1 0x2d 0xfc "$R" "one is on with a voltage that is not Samsung's; nothing is switched" "one on with another voltage: nothing is changed, not even the other's"
want on_other_58 1 0x6d 0x3c "$R" "one is on with a voltage that is not Samsung's; nothing is switched" "the same the other way round"
want volts_error 1 0x2c 0x3c "$R$V59" "0x59 did not take Samsung's voltage; nothing is switched" "error at the voltage: nothing is switched"
want volts_ignored 1 0x2c 0x3c "$R$V59" "0x59 did not take Samsung's voltage; nothing is switched" "the voltage reported as set, but it is not: noticed"
want volts_shifted 1 0x2c 0x31 "$R$V59" "0x59 did not take Samsung's voltage; nothing is switched" "one step beside it: noticed"
want volts_dies 1 0x2c 0x30 "${R}v0x59=0x30 " "0x59 did not take Samsung's voltage; nothing is switched" "no answer after the voltage: nothing is switched"
want error_58 1 0x2c 0x30 "${R}w0x58=0xc0 r0x58 w0x58=0x00 r0x58 " "the APM reports error 2" "error at the first: the second is not tried"
want error_59 1 0x2c 0x30 "${R}w0x58=0xc0 r0x58 w0x59=0xc0 r0x59 w0x59=0x00 r0x59 w0x58=0x00 r0x58 " "the APM reports error 2" "error at the second: the first is switched off again"
want ignored 1 0x2c 0x30 "${R}w0x58=0xc0 r0x58 w0x58=0x00 r0x58 " "0x58 did not come on as it should" "success reported but nothing happened: noticed"
want shifted 1 0x2c 0x30 - "0x59 did not come on as it should" "a voltage that moves: switched off again"
want dead 1 0x2c 0x30 "" "no answer from the APM" "no answer: nothing is switched"
want dies 1 0xec 0x30 "${R}w0x58=0xc0 " "0x58 may still be on" "no answer halfway: says what may still be on"
want usage 2 0x2c 0x30 "" "zpower read" "an unknown command only shows the help"
want busy 1 0x2c 0x30 "" "already running" "a second one at the same time does not start"

echo "== a damaged table"
for t in "t_none|no channel table" "t_ones|no channel table" "t_many|no channel table" "t_missing|channel 2 is not among the 9" \
	"t_low|the channel's word at 16" "t_high|the channel's word at 48" "t_odd|the channel's word at 20" \
	"t_reach|the queue reaches out" "t_len|the queue cannot be right" "t_long|the queue cannot be right" \
	"t_size|the queue cannot be right" "p_in|position 16 in a queue of 16" "p_in2|position 99 in a queue of 16"; do
	want "${t%%|*}" 1 0x2c 0x30 "" "${t#*|}" "${t%%|*}: stops: ${t#*|}"
	grep -q '^w' "$ALL/${t%%|*}/log" && say FAIL "${t%%|*}: something was written"
done
want p_out 1 0x2c 0x30 "" "position 16 in a queue of 16" "p_out: stops: position 16 in a queue of 16"
grep -q "^w $((0x15900008)) " "$ALL/p_out/log" && say FAIL "p_out: rang the doorbell"

echo "== requests that must not leave"
for t in motor_on motor_read volts volts_high volts_swapped volts_motor all_bits plain_write odd_mode sneaky sneaky2; do want $t 1 0x2c 0x30 "" "REFUSED" "$t: refused"; done
for t in motor_look set_motor; do want $t 1 0x2c 0x30 "" "0x60 is not one of the touchscreen's" "$t: refused"; done
want far_write 1 0x2c 0x30 "" "outside the APM's memory" "far_write: refused"
want low_read 1 0x2c 0x30 "" "outside the APM's memory" "low_read: refused"
for t in motor_on motor_read motor_look set_motor volts volts_high volts_swapped volts_motor all_bits plain_write odd_mode sneaky sneaky2 far_write low_read; do
	[ ! -s "$ALL/$t/log" ] || say FAIL "$t: memory was accessed: $(head -n 2 "$ALL/$t/log")"
done

echo "== all of them together"
b=$((0x02039000)) ok="" bad=""
for i in 0 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do for w in 0 4 8 12; do ok="$ok $((b + 0x8100 + 16 * i + w))"; done; done
ok="$ok $((b + 0x8004)) $((b + 0x8008)) $((0x15900008)) $((0x15900020))"
bad=$(cat "$ALL"/*/log | sed -n 's/^w \([0-9]*\) .*/\1/p' | sort -u | grep -vxF "$(tr ' ' '\n' <<< "${ok# }")")
[ -z "$bad" ] && say ok "only the queue to the APM, the two positions and the mailbox were ever written" || say FAIL "written: $bad"
bad=$(cat "$ALL"/*/log | sed -n 's/^r \([0-9]*\)$/\1/p' | sort -un | awk -v a=$((b + 0x3000)) -v z=$((b + 0x2fffc)) '$1 < a || $1 > z')
[ -z "$bad" ] && say ok "nothing outside the APM's readable memory was ever read" || say FAIL "read: $bad"
bad=$(cat "$ALL"/*/log | grep -E '^(m|x)' | grep -vE '^m (0 0x5[89] 0x00 0x00|2 0x5[89] 0x(c0|00) 0xc0|2 0x58 0x2c 0x3f|2 0x59 0x30 0x3f)$')
[ -z "$bad" ] && say ok "$(cat "$ALL"/*/log | grep -c '^m') messages reached the APM, all of the eight allowed kinds" || say FAIL "$bad"
[ -z "$(ls -d "$ALL"/*/zpower.lock | grep -v /busy/)" ] && say ok "no lock is left behind" || say FAIL "$(ls -d "$ALL"/*/zpower.lock)"
early=$(grep -c 'to the power chip: function 2' "$ALL/on/kmsg")
[ "$early" = 2 ] && say ok "each change is in the kernel log" || say FAIL "changes in the log: $early"

[ $fails = 0 ] && echo "POWER_OK" || { echo "$fails failed"; exit 1; }
