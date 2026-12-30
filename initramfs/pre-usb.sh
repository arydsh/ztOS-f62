# Galaxy F62: check that the USB block is powered, load its drivers, then switch
# the USB port over to the phone's processor. Sourced by init (as
# /etc/zboot/pre-usb) right before usb_up, with its log() and arg() at hand.
#
# Adapted from kernel/beyond1lte/pre-usb.sh of github.com/x13alx/ztOS-beyond1lte
# (f7c94c8, GPL-3.0), which came from omonullos-beyondx (b05e159). The touch and
# flash buses are left out: this image does not describe them. The addresses are
# the Exynos 9820's. Samsung builds the F62's kernel with the same clock and
# power tables (cal-if/exynos9820) and lists the same blocks for the 9825.
#
# Reading an unpowered or gated Exynos block hangs the bus with no message, so
# every step goes to the kernel log first: onto the screen, and into the 16 KB of
# it that survive a reset (ramoops in exynos9825-f62.dts). Recovery shows those
# as /sys/fs/pstore/pmsg-ramoops-0; the last line there names the read that hung.

USB_PRODUCT="Galaxy F62 zboot rescue"
USB_SERIAL=f62

pm() {
	echo "zboot| $*" > /dev/kmsg 2>/dev/null
}

rd() {	# rd <name> <address>: read 32 bits, logged before and after
	pm "rd $1 $2"
	v=$(devmem "$2" 32 2>/dev/null)
	log "usb-probe: $1 [$2] = ${v:-?}"
}

# A CLK_CON_GAT register is off only when MANUAL (bit 20) is set and
# CG_VALUE (bit 21) is not; otherwise the hardware runs it.
gate_on() {
	[ $(( ($1 >> 20) & 3 )) -ne 1 ]
}

pre_usb() {
	pm "zboot pre-usb $(cut -d' ' -f1 /proc/uptime)"

	# the PMU and the top clock unit are always on
	rd pmu.fsys0a.config 0x15862200
	rd pmu.fsys0a.status 0x15862204
	st=$v
	rd pmu.usb20.phy_ctrl 0x1586072c
	rd cmu_top.gate.fsys0a_bus 0x1a242060
	g1=$v
	rd cmu_top.gate.fsys0a_usb31drd 0x1a242064
	g2=$v
	if [ -z "$st" ] || [ $((st & 1)) -ne 1 ]; then
		log "usb-probe: FSYS0A is powered off; not loading the USB drivers"
		pm "stop: fsys0a off"
		return 1
	fi
	if [ -z "$g1" ] || [ -z "$g2" ] || ! gate_on "$g1" || ! gate_on "$g2"; then
		log "usb-probe: a top gate into FSYS0A is off; not loading the USB drivers"
		pm "stop: top gate off"
		return 1
	fi

	rd cmu_fsys0a.mux.bus_user 0x10a00100
	rd cmu_fsys0a.mux.usb31drd_user 0x10a00120
	rd cmu_fsys0a.gate.aclk_bus 0x10a02014
	rd cmu_fsys0a.gate.aclk_phyctrl 0x10a0201c
	rd cmu_fsys0a.gate.bus_clk_early 0x10a02020
	rd cmu_fsys0a.gate.ref_clk_40 0x10a02024
	rd usbcon.ctrl_ver 0x10b00000
	rd usbcon.linkctrl 0x10b00004
	rd usbcon.clkrst 0x10b00020
	rd usbcon.hsp 0x10b00054
	rd dwc3.gsnpsid 0x10c0c120

	for m in $(cat /lib/modules/zboot/order); do
		pm "insmod $m"
		if insmod "/lib/modules/zboot/$m" 2>/run/insmod.err; then
			log "usb-probe: insmod $m"
		else
			log "usb-probe: insmod $m failed: $(cat /run/insmod.err)"
		fi
	done
	pm "modules loaded $(cut -d' ' -f1 /proc/uptime)"
	muic
	usb_watch &
	USB_WATCH_PID=$!
}

# --- MAX77705 ------------------------------------------------------------------
# The USB pair goes through the MAX77705's switch, which only Samsung's driver
# closes. The chip is reached through its USB-C firmware's mailbox at I2C 0x25
# (Samsung's max77705_usbc.c): the opcode and its data at 0x21.., 0x00 at 0x41 to
# end it, the answer at 0x51. CTRL1_R 0x05 reads the switch, CTRL1_W 0x06 sets
# it; 0x09 is COM_USB (max77705-muic.h). The switch is written only with
# zboot.muic=usb on the command line. No charger register is touched.
ic() {	# ic <addr> <reg>: one byte, logged
	pm "i2cget $1 $2"
	v=$(i2cget -y "$IBUS" "$1" "$2" 2>&1)
	log "muic: i2c $1 [$2] = $v"
}

# One opcode at a time: the next goes out only after the firmware's APCmdResI
# (UIC_INT bit 7, cleared by reading it) has come for the last one.
uic_int() {
	v=$(i2cget -y "$IBUS" 0x25 0x02 2>/dev/null)
	echo "${v:-0}"
}

mbox() {	# mbox <name> <opcode> [data]: one opcode, answer logged
	n=$1
	shift
	pm "mbox $n $*"
	log "muic: $n: UIC_INT before = $(uic_int)"
	if [ $# -gt 1 ]; then
		i2ctransfer -y "$IBUS" w$(($# + 1))@0x25 0x21 "$@"
	else
		i2cset -y "$IBUS" 0x25 0x21 "$1"
	fi
	i2cset -y "$IBUS" 0x25 0x41 0x00
	i=0
	u=0
	while [ $i -lt 50 ]; do
		u=$(uic_int)
		[ $((u & 0x80)) -ne 0 ] && break
		i=$((i + 1))
		sleep 0.02
	done
	v=$(i2ctransfer -y "$IBUS" w1@0x25 0x51 r2 2>&1)
	log "muic: $n: UIC_INT $u after $i polls, answer (opcode, data) = $v"
}

muic() {
	[ -f /lib/modules/zboot/i2c-exynos5.ko ] || return 0
	pm "zboot muic $(cut -d' ' -f1 /proc/uptime)"
	rd cmu_cmgp.gate.usi3_ipclk 0x15c02088
	gi=$v
	rd cmu_cmgp.gate.usi3_pclk 0x15c0208c
	gp=$v
	if [ -z "$gi" ] || [ -z "$gp" ] || ! gate_on "$gi" || ! gate_on "$gp"; then
		log "muic: a USI_CMGP3 gate is off; not loading the I2C driver"
		pm "stop: usi3 gate off"
		return 1
	fi
	rd sysreg_cmgp.usi3_mode 0x15c22030
	mode=$v
	rd gpio_cmgp.gpm12_con 0x15c30180
	c12=$v
	rd gpio_cmgp.gpm13_con 0x15c301a0
	c13=$v
	# On the S10 5G, S-Boot leaves this bus as plain pins. Set it up the way
	# Samsung's kernel does: SW_CONF 4 is I2C, hsi2c45-bus (gpm12-0, gpm13-0,
	# the same pins on the F62) is function 2, no pull.
	if [ $((mode & 4)) -eq 0 ] || [ $((c12 & 15)) -ne 2 ] || [ $((c13 & 15)) -ne 2 ]; then
		pm "setup usi3 as i2c"
		log "muic: setting USI_CMGP3 up as I2C (SW_CONF 4, gpm12-0/gpm13-0 function 2, no pull)"
		devmem 0x15c22030 32 4
		devmem 0x15c30188 32 $(( $(devmem 0x15c30188 32) & ~15 ))
		devmem 0x15c301a8 32 $(( $(devmem 0x15c301a8 32) & ~15 ))
		devmem 0x15c30180 32 $(( ($(devmem 0x15c30180 32) & ~15) | 2 ))
		devmem 0x15c301a0 32 $(( ($(devmem 0x15c301a0 32) & ~15) | 2 ))
		rd sysreg_cmgp.usi3_mode 0x15c22030
		mode=$v
		rd gpio_cmgp.gpm12_con 0x15c30180
		c12=$v
		rd gpio_cmgp.gpm13_con 0x15c301a0
		c13=$v
	fi
	if [ $((mode & 4)) -eq 0 ] || [ $((c12 & 15)) -ne 2 ] || [ $((c13 & 15)) -ne 2 ]; then
		log "muic: USI_CMGP3 is not set up as I2C; not loading the I2C driver"
		pm "stop: usi3 not i2c"
		return 1
	fi
	rd hsi2c.usi_con 0x15d600c4
	# USI_RESET (bit 0) holds the pads until cleared
	if [ -n "$v" ] && [ $((v & 1)) -eq 1 ]; then
		pm "clear usi_reset"
		devmem 0x15d600c4 32 0
		rd hsi2c.usi_con 0x15d600c4
	fi
	pm "insmod i2c-exynos5.ko"
	if ! insmod /lib/modules/zboot/i2c-exynos5.ko 2>/run/insmod.err; then
		log "muic: insmod i2c-exynos5.ko failed: $(cat /run/insmod.err)"
		return 1
	fi
	IBUS=$(ls -d /sys/bus/platform/devices/15d60000.i2c/i2c-* 2>/dev/null | head -n1)
	IBUS=${IBUS##*/i2c-}
	if [ -z "$IBUS" ]; then
		log "muic: no I2C adapter for 15d60000.i2c"
		return 1
	fi
	log "muic: MAX77705 bus is i2c-$IBUS"
	ic 0x66 0x00	# PMICID1: nothing is sent to a chip that does not answer
	case $v in 0x[0-9a-fA-F][0-9a-fA-F]) ;; *)
		log "muic: no MAX77705 at 0x66; the USB switch stays as it is"
		pm "stop: no max77705"
		return 1 ;;
	esac
	ic 0x66 0x01	# PMICREV
	ic 0x25 0x00	# UIC_HW_REV
	ic 0x25 0x01	# UIC_FW_REV
	ic 0x25 0x06	# USBC_STATUS1
	ic 0x25 0x08	# BC_STATUS: bit 7 VBUS, bits 1:0 charger type (1 = SDP)
	ic 0x25 0x0a	# CC_STATUS0
	ic 0x25 0x0b	# CC_STATUS1
	mbox CTRL1_R 0x05
	if [ "$(arg zboot.muic)" = usb ]; then
		log "muic: CTRL1_W 0x09 (USB pair to the processor)"
		mbox CTRL1_W 0x06 0x09
		mbox CTRL1_R 0x05
	fi
	pm "muic done $(cut -d' ' -f1 /proc/uptime)"
}

# Once a second for 15 s: what the PHY sees on the wire and what the controller
# does. Read-only, and only blocks the probe above found powered.
usb_watch() {
	i=0
	while [ $i -lt 15 ]; do
		sleep 1
		i=$((i + 1))
		l="$(cat /sys/class/udc/*/state 2>/dev/null)"
		for a in 0x10b00054 0x10b0005c 0x10b00020 0x10c0c704 0x10c0c70c; do
			l="$l $(devmem $a 32 2>/dev/null)"
		done
		log "usb-watch $i: udc hsp hsp_test clkrst dctl dsts: $l"
	done
}

# Added for the F62: a second way in. init opens a shell on the network part of
# the USB gadget only; this one is on its serial part, which Windows shows as a
# COM port (both drivers come with Windows 11: usbncm.inf, usbser.inf).
#
# Only once the phone stays in its rescue shell, which init marks with /run/zboot.hold.
# Otherwise init removes the gadget before the installed system takes over, and the
# kernel does not let go of the serial part while somebody has it open. A computer at
# the other end gets it closed in time. Without one nothing does: the phone would stop
# there for good, with its startup text on the screen.
serial_shell() {
	while [ ! -e /run/zboot.hold ] || [ ! -c /dev/ttyGS0 ]; do sleep 1; done
	log "serial: shell on ttyGS0"
	while :; do
		setsid sh -c 'exec sh -i </dev/ttyGS0 >/dev/ttyGS0 2>&1'
		sleep 1
	done
}

pre_usb
serial_shell &
SERIAL_SHELL_PID=$!
