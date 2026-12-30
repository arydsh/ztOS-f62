#!/bin/sh
# zpower: the two supplies of the Galaxy F62's touchscreen.
#
#   zpower table   where the power chip's message queue is; sends nothing
#   zpower read    ask the power chip how the two are set; changes nothing in it
#   zpower on      switch on what is off, with Samsung's voltage
#   zpower off     switch off what "zpower on" switched on
#
# Adapted from kernel/beyond1lte/zacpm-b1lte.sh of github.com/x13alx/ztOS-beyond1lte
# (f7c94c8, GPL-3.0), which came from omonullos-beyondx (b05e159).
#
# Both are in the main power chip, an S2MPS19:
#   0x58  LDO19M  tsp_io_ldo    1.8 V
#   0x59  LDO20M  tsp_avdd_ldo  3.0 V
# The S10 uses 0x60 (LDO27M) for the second one. On the F62 that is the vibration
# motor, so this script must never be given 0x60.
#
# In each register bits 7:6 are the mode (0 off, 3 on) and bits 5:0 the voltage.
# Samsung's kernel gives each of the two one fixed voltage, then switches it on. The
# chip keeps that through a restart, but not once the phone was really off: then the
# F62 comes up with another setting for LDO20M (0x3c instead of 0x30). So a supply
# that is off gets Samsung's voltage first. If one is on with another voltage,
# nothing is changed or switched.
#
# Only the phone's power processor (APM) talks to that chip. A request is a
# message in a queue in the APM's memory, followed by a ring on its mailbox; that
# is so even for reading. Queue and message as in Samsung's acpm_ipc.c and
# acpm_mfd.c; the F62's device tree gives the same addresses and channel as the
# S10's.

SRAM=0x02039000		# the APM's memory
FIRST=$((0x3000))	# below this it cannot be read
LAST=$((0x2fffc))
TABLE=$((0x7000))	# initdata-base in the device tree
MBOX=0x15900000
CHANNEL=2		# acpm-ipc-channel of s2mps19mfd
LOCK=/run/zpower.lock
MARK=/run/zpower.on	# .0x58, .0x59: switched on by this script

pm() {
	echo "zboot| zpower: $*" > /dev/kmsg 2>/dev/null
}

say() {
	echo "zpower: $*"
	pm "$*"
}

stop() {
	say "STOP: $*"
	exit 1
}

hex() { printf '0x%0*x' "${2:-2}" "$1"; }

# --- the queue ----------------------------------------------------------------------
# No access outside the readable part of the APM's memory, whatever a damaged
# table says.
inside() {
	[ "$1" -ge $FIRST ] && [ "$1" -le $LAST ] && [ $(($1 % 4)) -eq 0 ]
}

rd() {	# rd <address>: the value in v
	v=$(devmem "$1" 32 2>/dev/null)
	[ -n "$v" ] || stop "$(hex "$1" 8) cannot be read"
	v=$((v))
}

srd() {
	inside "$1" || stop "asked to read $(hex "$1" 5), outside the APM's memory"
	rd $((SRAM + $1))
}

swr() {
	inside "$1" || stop "asked to write $(hex "$1" 5), outside the APM's memory"
	devmem $((SRAM + $1)) 32 "$2"
}

field() {	# field <offset>: a word of the channel's entry, which has to be a place in that memory
	srd $((entry + $1))
	inside "$v" || stop "the channel's word at $1 is $(hex "$v" 8), not a place in the APM's memory"
}

find_queue() {
	pm "reading the APM's table at $(hex $((SRAM + TABLE)) 8)"
	srd $((TABLE + 8)); table=$v
	srd $((TABLE + 24)); n=$v
	[ "$n" -ge 1 ] && [ "$n" -le 31 ] && inside "$table" || stop "no channel table (at $(hex "$table" 8), $n channels)"
	i=0
	while :; do
		[ $i -lt "$n" ] || stop "channel $CHANNEL is not among the $n"
		entry=$((table + 72 * i))
		srd $entry
		[ "$v" -ne $CHANNEL ] || break
		i=$((i + 1))
	done
	# the table names them as the APM sees them: what it receives we send
	field 16; out_rear=$v
	field 20; out_front=$v
	field 24; out=$v
	field 40; in_rear=$v
	field 44; in_front=$v
	field 48; in=$v
	srd $((entry + 52)); len=$v
	srd $((entry + 56)); size=$v
	[ "$len" -ge 2 ] && [ "$len" -le 256 ] && [ "$size" -ge 16 ] && [ "$size" -le 256 ] && [ $((size % 4)) -eq 0 ] ||
		stop "the queue cannot be right: $len messages of $size bytes"
	inside $((out + len * size - 4)) && inside $((in + len * size - 4)) || stop "the queue reaches out of the APM's memory"
}

place() {	# place <address>: a position in the queue, in v
	srd "$1"
	[ "$v" -lt "$len" ] || stop "position $v in a queue of $len"
}

# Take what has come back. Is the answer to message <number> among it? 0 only
# clears the queue.
answers() {
	got=
	place "$in_front"; f=$v
	place "$in_rear"; k=$v
	at=$k
	while [ "$at" -ne "$f" ]; do
		srd $((in + size * at))
		if [ $(((v >> 16) & 63)) -eq "$1" ]; then
			srd $((in + size * at + 4))
			reply=$v got=1
		fi
		at=$(((at + 1) % len))
	done
	[ "$k" -ne "$f" ] || [ "$1" -eq 0 ] || return 0
	swr "$in_rear" "$f"
	devmem $((MBOX + 0x20)) 32 $((1 << CHANNEL))	# INTCR1: seen
}

send() {	# send <word 0> <word 1>
	place "$out_front"; f=$v
	next=$(((f + 1) % len))
	place "$out_rear"
	[ "$v" -ne $next ] || stop "the APM's queue is full"
	swr $((out + size * f)) "$1"
	swr $((out + size * f + 4)) "$2"
	swr $((out + size * f + 8)) 0
	swr $((out + size * f + 12)) 0
	swr "$out_front" $next
	devmem $((MBOX + 0x08)) 32 $((1 << (16 + CHANNEL)))	# INTGR0: ring
}

# --- the messages --------------------------------------------------------------------
# All that may ever be asked of the power chip.
allowed() {	# allowed <function> <register> <value> <mask>
	[ $# -eq 4 ] || return 1
	case "$*" in
	"0 0x58 0 0" | "0 0x59 0 0") ;;			# read
	"2 0x58 0xc0 0xc0" | "2 0x59 0xc0 0xc0") ;;	# mode 3, on
	"2 0x58 0x00 0xc0" | "2 0x59 0x00 0xc0") ;;	# mode 0, off
	"2 0x58 0x2c 0x3f" | "2 0x59 0x30 0x3f") ;;	# Samsung's voltage, the mode as it is
	*) return 1 ;;
	esac
}

# Messages are numbered 1 to 63. Not from 1 each time, or a late answer to an
# earlier run could be taken for one to this.
read -r seq _ < /proc/uptime
seq=${seq%.*}

ask() {	# ask <function> <register> <value> <mask>: the value that comes back in a
	allowed "$@" || stop "REFUSED: function $1, register $2, value $3, mask $4"
	pm "to the power chip: function $1, register $2, value $3, mask $4"
	t=0
	while [ $t -lt 3 ]; do	# doing any of these twice is the same as once
		t=$((t + 1))
		answers 0
		seq=$((seq % 63 + 1))
		send $((seq << 16 | 1 << 8 | $2)) $(($1 | $3 << 8 | $4 << 16))	# type 1: the power chip itself
		w=0
		while [ $w -lt 100 ]; do
			w=$((w + 1))
			usleep 2000
			answers $seq
			[ -n "$got" ] || continue
			a=$(((reply >> 8) & 255)) e=$(((reply >> 24) & 255))
			[ $e -eq 0 ] && return 0
			say "register $2: the APM reports error $e"
			return 1
		done
	done
	say "register $2: no answer from the APM"
	return 1
}

supply() {	# supply <register>: its name, and Samsung's voltage for it in volts
	case $1 in
	0x58) name="LDO19M, tsp_io 1.8 V" volts=0x2c ;;
	0x59) name="LDO20M, tsp_avdd 3.0 V" volts=0x30 ;;
	*) stop "register $1 is not one of the touchscreen's" ;;
	esac
}

look() {	# look <register>: its mode in mode, off or on in is, yes or no in right for the voltage
	supply "$1"
	ask 0 "$1" 0 0 || return 1
	mode=$((a >> 6))
	case $mode in
	0) is=off ;;
	*) is=on ;;	# 1 and 2 also give power, on conditions that hold while the phone is awake
	esac
	right=yes what="$1 = $(hex $a): $is (mode $mode)"
	if [ $((a & 63)) -ne $((volts)) ]; then
		right=no what="$what, voltage setting $((a & 63)) instead of Samsung's $((volts))"
	fi
	say "$name: $what"
}

set_volts() {	# set_volts <register>, once look has found it off with another voltage
	supply "$1"
	ask 2 "$1" $volts 0x3f
	sent=$?
	look "$1" && [ $sent -eq 0 ] && [ $right = yes ] && [ $is = off ] && return 0
	say "$1 did not take Samsung's voltage; nothing is switched"
	return 1
}

switch() {	# switch <register> on|off, once look has found it the other way round
	if [ "$2" = on ]; then bits=0xc0; else bits=0x00; fi
	ask 2 "$1" $bits 0xc0
	sent=$?
	look "$1" && [ $sent -eq 0 ] && [ $right = yes ] && [ $((mode << 6)) -eq $((bits)) ]
}

switch_on() {
	if switch "$1" on; then
		: > "$MARK.$1"
		return 0
	fi
	say "$1 did not come on as it should; switching it off again"
	switch "$1" off || say "$1 may still be on"
	return 1
}

# Samsung's order and pauses (sec_ts_power, sec_ts_start_device): 1.8 V, 1 ms,
# 3.0 V, 70 ms for the chip to start; off the other way round, with 4 ms between.
power_on() {
	look 0x58 || return 1; io=$is io_right=$right
	look 0x59 || return 1; avdd=$is avdd_right=$right
	case "$io $io_right, $avdd $avdd_right" in *"on no"*)
		say "one is on with a voltage that is not Samsung's; nothing is switched"
		return 1
		;;
	esac
	if [ $io = on ] && [ $avdd = on ]; then
		say "both are on already; nothing is switched"
		return 0
	fi
	# both voltages before anything is on
	[ $io_right = yes ] || set_volts 0x58 || return 1
	[ $avdd_right = yes ] || set_volts 0x59 || return 1
	if [ $io = off ]; then
		switch_on 0x58 || return 1
		usleep 1000
	fi
	if [ $avdd = off ] && ! switch_on 0x59; then
		power_off
		return 1
	fi
	usleep 70000
}

power_off() {
	r=0
	for reg in 0x59 0x58; do
		[ -e "$MARK.$reg" ] || continue
		if switch $reg off; then rm -f "$MARK.$reg"; else say "$reg may still be on"; r=1; fi
		usleep 4000
	done
	return $r
}

# --- commands ------------------------------------------------------------------------
case "$1" in
table | read | on | off) ;;
*) sed -n '4,7s/^# *//p' "$0"; exit 2 ;;
esac
# nothing to switch off: leave the APM alone
[ "$1" != off ] || ls $MARK.* > /dev/null 2>&1 || exit 0
mkdir $LOCK 2>/dev/null || { echo "zpower: already running ($LOCK)"; exit 1; }
trap 'rmdir $LOCK' EXIT
trap 'exit 1' INT TERM HUP

find_queue
case "$1" in
table)
	say "$n channels at $(hex "$table" 5), number $CHANNEL is entry $i: $len messages of $size bytes"
	place "$out_rear"; b=$v
	place "$out_front"; say "to the APM: at $(hex "$out" 5), read up to $b, written up to $v"
	place "$in_rear"; b=$v
	place "$in_front"; say "from the APM: at $(hex "$in" 5), read up to $b, written up to $v"
	;;
read) look 0x58 && look 0x59 ;;
on) power_on ;;
off) power_off ;;
esac
