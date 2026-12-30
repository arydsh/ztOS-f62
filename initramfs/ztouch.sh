#!/bin/sh
# ztouch: start the Galaxy F62's touchscreen.
#
#   ztouch look       set its bus up and ask the chip who it is
#   ztouch on         the same, then attach the driver. Only if the chip does not
#                     answer are its supplies looked at, and switched on (zpower)
#   ztouch test [s]   show the touches on the screen for up to s seconds (60)
#   ztouch off        detach the driver, switch off what zpower switched on
#
# Adapted from kernel/beyond1lte/ztouch-b1lte.sh and pre-usb.sh (touch_i2c) of
# github.com/x13alx/ztOS-beyond1lte (f7c94c8, GPL-3.0), which came from
# omonullos-beyondx (b05e159).
#
# The chip is an S6SY771 at 0x48 on hsi2c_10 (USI03 of the PERIC0 block). Reading
# a block whose clock is off hangs the phone, so each read goes to the kernel log
# first, where recovery finds it, and the clocks are read before the block.
# Nothing is ever written to the chip's firmware.

BUS=104b0000.i2c
PLACE=/sys/bus/platform/devices/$BUS
BUS_DRIVER=/sys/bus/platform/drivers/exynos5-hsi2c
DRIVER=/sys/bus/i2c/drivers/s6sy761
PROBE=/sys/bus/i2c/drivers_autoprobe
ERR=/run/ztouch.err

pm() {
	echo "zboot| ztouch: $*" > /dev/kmsg 2>/dev/null
}

say() {
	echo "ztouch: $*"
	pm "$*"
}

stop() {
	say "STOP: $*"
	exit 1
}

rd() {	# rd <name> <address>: read 32 bits, logged first
	pm "rd $1 $2"
	v=$(devmem "$2" 32 2>/dev/null)
	echo "ztouch: $1 [$2] = ${v:-?}"
	[ -n "$v" ] || stop "$1 cannot be read"
}

running() {	# running <name> <address>: a gate is off only when bit 20 (manual) is set and bit 21 is not
	rd "$1" "$2"
	[ $(((v >> 20) & 3)) -ne 1 ] || stop "$1 is off"
}

# --- the bus -----------------------------------------------------------------------
find_bus() {
	n=$(ls -d $PLACE/i2c-* 2>/dev/null | head -n 1)
	n=${n##*/i2c-}
	chip=$n-0048
	[ -n "$n" ]
}

# How fast is the clock that the device tree calls 200 MHz? On the S10 it is
# PLL_SHARED2 (800 MHz) / 2 / 2.
clock() {
	rd cmu_top.pll.shared2 0x1a2401a0; pll=$v
	rd cmu_top.div.shared2_div2 0x1a2418e4; d1=$v
	rd cmu_top.mux.peric0_ip 0x1a2410bc; mux=$v
	rd cmu_top.div.peric0_ip 0x1a2418a8; d2=$v
	rd cmu_peric0.mux.usi03_user 0x104001e0; user=$v
	rd cmu_peric0.div.usi03 0x10401810; d3=$v
	p=$(((pll >> 8) & 63))
	if [ $((user & 16)) -eq 0 ]; then
		mhz=26	# the crystal: the bus is only slower
	elif [ $((mux & 1)) -eq 1 ] && [ $p -gt 0 ]; then
		mhz=$((26 * ((pll >> 16) & 1023) / p >> (pll & 7)))
		mhz=$((mhz / ((d1 & 1) + 1) / ((d2 & 15) + 1)))
	else
		stop "the clock of the bus comes from an unknown place"
	fi
	mhz=$((mhz / ((d3 & 15) + 1)))
	say "the bus runs from $mhz MHz"
	[ $mhz -gt 0 ] && [ $mhz -le 200 ] || stop "that is not the 200 MHz the device tree gives"
}

change() {	# change <address> <bits to clear> <bits to set>
	devmem "$1" 32 $((($(devmem "$1" 32) & ~$2) | $3))
}

bus_up() {
	find_bus && return 0
	[ -d $BUS_DRIVER ] || stop "the I2C driver is not loaded; the muic lines in the kernel log say why"

	running cmu_top.gate.peric0_bus 0x1a2420bc
	running cmu_top.gate.peric0_ip 0x1a2420c0
	running cmu_peric0.gate.sysreg_pclk 0x10402058
	running cmu_peric0.gate.gpio_pclk 0x10402018
	running cmu_peric0.gate.usi03_ipclk 0x1040209c
	running cmu_peric0.gate.usi03_pclk 0x104020a0
	clock

	# as Samsung's kernel has it: SW_CONF 4 is I2C; hsi2c10-bus is gpp1-4 and
	# gpp1-5 (bits 23:16) as function 2, no pull, drive 0
	rd sysreg_peric0.usi03_mode 0x1042101c
	rd gpio_peric0.gpp1_con 0x10430020
	rd gpio_peric0.gpp1_pud 0x10430028
	rd gpio_peric0.gpp1_drv 0x1043002c
	pm "setting USI03 up as I2C"
	devmem 0x1042101c 32 4
	change 0x10430028 0xff0000 0
	change 0x1043002c 0xff0000 0
	change 0x10430020 0xff0000 0x220000
	rd sysreg_peric0.usi03_mode 0x1042101c; mode=$v
	rd gpio_peric0.gpp1_con 0x10430020
	[ $((mode & 4)) -ne 0 ] && [ $((v & 0xff0000)) -eq $((0x220000)) ] || stop "the pins did not become an I2C bus"
	rd hsi2c10.usi_con 0x104b00c4
	if [ $((v & 1)) -eq 1 ]; then	# USI_RESET holds the pins until cleared
		pm "clearing usi_reset"
		devmem 0x104b00c4 32 0
		rd hsi2c10.usi_con 0x104b00c4
	fi

	# the bus gets its driver; the chip's own waits until the chip has answered
	pm "handing the bus to its driver"
	echo 0 > $PROBE
	echo > $PLACE/driver_override
	echo $BUS > $BUS_DRIVER/bind 2> $ERR
	echo 1 > $PROBE
	find_bus || stop "the bus did not start: $(cat $ERR)"
	say "its bus is i2c-$n"
}

# --- the chip ----------------------------------------------------------------------
ask() {
	i2ctransfer -y "$n" "$@" 2> $ERR
}

answers() {	# answers <tries>: does the chip answer, and does its own program run?
	k=1
	until state=$(ask w1@0x48 0x55 r1); do
		if [ $k -ge "$1" ]; then
			say "no answer from the chip: $(cat $ERR)"
			return 1
		fi
		k=$((k + 1))
		usleep 50000
	done
	say "the chip answers: state $state, id $(ask w1@0x48 0x22 r5), firmware $(ask w1@0x48 0x21 r1), panel $(ask w1@0x48 0x23 r11)"
	case $state in
	0x20) ;;
	0x10) stop "it waits in its boot loader, without its own program" ;;
	*) stop "its state is unknown" ;;
	esac
}

# The chip sometimes needs another start (seen on the S10 5G), so three tries.
power_up() {
	for t in 1 2 3; do
		[ "$t" = 1 ] || sleep 1
		zpower on || stop "its supplies could not be switched on"
		answers 10 && return 0
		zpower off || stop "its supplies could not be switched off"
	done
	stop "it does not answer, although its supplies are on"
}

attach() {
	pm "attaching the driver to $chip"
	echo "$chip" > $DRIVER/bind 2> $ERR && return 0
	say "the driver did not attach: $(cat $ERR)"
	return 1
}

on() {
	bus_up
	if [ -e "/sys/bus/i2c/devices/$chip/driver" ]; then
		say "already on"
		return 0
	fi
	answers 1 || power_up
	if ! attach; then
		# The driver waits for the message a chip sends once, after its
		# start. If that has been read before, only a restart brings it
		# back: command 0x12 and 0.1 s, as in Samsung's sec_ts_sw_reset.
		say "restarting the chip"
		ask w1@0x48 0x12 || stop "it does not take the command: $(cat $ERR)"
		usleep 100000
		answers 10 && attach || stop "no touchscreen"
	fi
	say "the touchscreen is on"
}

# Left to itself the kernel puts the chip to sleep (command 0xe4, 4) as it detaches
# the driver. Samsung's driver never does that, and what starts next, recovery for
# one, has to find it awake: "on" makes that command 0xe4, 0, normal mode.
off() {
	if find_bus && [ -e "/sys/bus/i2c/devices/$chip/driver" ]; then
		echo on > "/sys/bus/i2c/devices/$chip/power/control" || stop "the chip would be put to sleep"
		echo "$chip" > $DRIVER/unbind 2> $ERR || stop "the driver did not detach: $(cat $ERR)"
		say "the driver is detached"
	fi
	zpower off
}

case "$1" in
look)
	bus_up
	rd gpio_alive.gpa1_dat 0x15850024
	say "its interrupt line is $([ $((v & 1)) -eq 0 ] && echo "low: it has something to say" || echo high)"
	answers 1
	;;
on) on ;;
test) exec ztouchtest "${2:-60}" ;;
off) off ;;
*) sed -n '4,8s/^# *//p' "$0"; exit 2 ;;
esac
