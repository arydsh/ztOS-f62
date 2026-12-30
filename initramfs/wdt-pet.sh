# Galaxy F62: keep uniLoader's watchdog from firing while user space runs.
# Sourced by init (as /etc/zboot/early), with its log() and arg() at hand.
#
# Adapted from kernel/beyond1lte/wdt-pet.sh of github.com/x13alx/ztOS-beyond1lte
# (f7c94c8, GPL-3.0), which came from omonullos-beyondx (b05e159).
#
# uniLoader arms the watchdog at 0x10050000 for 30 s (board-f62.c). This loop
# reloads it every 5 s. If user space stops, so does the reload, and the phone
# restarts into recovery 30 s later. On purpose, from the USB shell:
#   touch /run/zboot.nopet
#
# Left out of the S10 version on purpose: feeding the charger's own watchdog and
# the charging loop. Nothing in this image reads the F62's battery temperature,
# so it must not keep the battery charging. On the S10 5G, charging stopped by
# itself about a minute after boot and the phone went on running from USB.

WDT=0x10050000

wdt_pet() {
	con=$(devmem $WDT 32)
	dat=$(devmem $((WDT + 4)) 32)
	cnt=$(devmem $((WDT + 8)) 32)
	log "wdt: WTCON $con WTDAT $dat WTCNT $cnt"
	# only the watchdog uniLoader set up: enabled (bit 5), reset (bit 0)
	if [ $((con & 0x21)) -ne $((0x21)) ] || [ $((dat)) -eq 0 ]; then
		log "wdt: not the one uniLoader armed; leaving it alone"
		return 1
	fi
	log "wdt: reloading every 5 s; touch /run/zboot.nopet to restart into recovery"
	(
		n=0
		while [ ! -e /run/zboot.nopet ]; do
			devmem $((WDT + 8)) 32 "$dat"
			n=$((n + 1))
			[ $((n % 12)) -eq 0 ] && log "wdt: alive, $n reloads"
			sleep 5
		done
		log "wdt: /run/zboot.nopet, reloads stop; reset in 30 s"
	) &
}

[ "$(arg zboot.wdt)" = pet ] && wdt_pet

# The S10 port's thermal guard: it reads the chip's own temperature sensors and,
# at 95 C, lets the watchdog reset the phone. zboot.thermal=off leaves it out.
#
# Added for the F62: a look at the sensors first. Reading a block whose clock is
# off hangs the phone, and sensors without the factory calibration zthermal
# expects would read far too hot and reset it for nothing.
TMU_TOP=0x10090000
TMU_SUB=0x100a0000

sensor() {	# sensor <block> <number>: its temperature in v, worked out as zthermal does
	t=$(devmem $(($1 + 4 * $2)) 32)
	w=$(devmem $(($1 + 0x84 + 4 * ($2 / 2))) 32)
	a=$((t & 0x1ff))
	b=$(((t >> 9) & 0x1ff))
	c=$(((w >> (16 * ($2 % 2))) & 0x1ff))
	if [ "$two" -eq 1 ] && [ "$b" -gt "$a" ]; then
		v=$(((c - a) * 60 / (b - a) + 25))
	else
		v=$((c - a + 25))
	fi
}

thermal_ok() {
	log "thermal: reading the sensors' clock gates"
	top=$(devmem 0x1002204c 32)
	sub=$(devmem 0x10022048 32)
	log "thermal: gates TOP $top SUB $sub"
	# off only when MANUAL (bit 20) is set and CG_VALUE (bit 21) is not
	[ -n "$top" ] && [ $(((top >> 20) & 3)) -ne 1 ] || return 1
	all=
	two=$((($(devmem $TMU_TOP 32) >> 23) & 1))
	for s in 0 1 2 3 4 5 6 7 8 9 10; do
		sensor $TMU_TOP $s
		all="$all $v"
	done
	if [ "$sub" = "$top" ]; then	# zthermal's own condition for this block
		two=$((($(devmem $TMU_SUB 32) >> 23) & 1))
		for s in 1 2 3 4 8 9; do
			sensor $TMU_SUB $s
			all="$all $v"
		done
	fi
	log "thermal: sensors in C:$all"
	for v in $all; do
		[ "$v" -lt 75 ] || return 1	# zthermal acts from 75 C on
	done
}

if [ "$(arg zboot.thermal)" != off ] && [ -x /bin/zthermal ]; then
	if thermal_ok; then
		log "thermal: guard on"
		/bin/zthermal &
	else
		log "thermal: these readings cannot be right just after a start; guard left off"
	fi
fi
