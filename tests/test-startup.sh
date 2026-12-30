#!/bin/sh
# Run pre-usb.sh and wdt-pet.sh against a simulated phone and look at every
# register they read or write. Needs no phone and no root.
#
#   tests/test-startup.sh
#
# devmem, insmod and the i2c tools are replaced by functions that keep the
# "registers" in files; the scripts' absolute paths are redirected to a
# temporary folder, nothing else in them changes.
HERE=$(cd "$(dirname "$0")/.." && pwd)
ALL=$(mktemp -d)
trap 'rm -rf "$ALL"' EXIT
fails=0

say() { printf '%-6s %s\n' "$1" "$2"; [ "$1" = ok ] || fails=$((fails + 1)); }
hex() { printf '0x%08x' $(($1)); }

phone() {	# phone <name>: a new simulated phone, as S-Boot leaves the S10 5G
	T=$ALL/$1
	mkdir -p "$T/mem" "$T/run" "$T/i2c" "$T/lib/modules/zboot" "$T/sys/bus/platform/devices/15d60000.i2c/i2c-7"
	: > "$T/log"; : > "$T/reads"; : > "$T/writes"; : > "$T/i2cwrites"; : > "$T/insmod"; : > "$T/kmsg"
	printf '%s\n' phy-exynos5-usbdrd.ko dwc3.ko dwc3-exynos.ko > "$T/lib/modules/zboot/order"
	: > "$T/lib/modules/zboot/i2c-exynos5.ko"
	set_reg 0x15862204 1		# FSYS0A powered
	set_reg 0x15d600c4 1		# USI_CMGP3 held in reset
	set_reg 0x15c22030 0		# not I2C yet
	set_reg 0x15c30180 1
	set_reg 0x15c301a0 1
	set_reg 0x15c30188 0x11111113
	set_reg 0x15c301a8 0x11111113
	set_reg 0x10050000 0xff39	# uniLoader's watchdog
	set_reg 0x10050004 23805
	set_reg 0x10050008 20000
	echo 0x15 > "$T/i2c/0x66-0x00"
	echo 0x3f > "$T/ctrl1"
	printf '#!/bin/sh\necho on > "%s/guard"\n' "$T" > "$T/zthermal"
	chmod +x "$T/zthermal"
	set_reg 0x1002204c 0; set_reg 0x10022048 0	# both sensor blocks clocked
	for b in 0x10090000 0x100a0000; do	# two-point calibration, 40 C everywhere
		set_reg $b 0x80b850		# c25 0x50, c85 0x5c, bit 23
		for s in 1 2 3 4 5 6 7 8 9 10; do set_reg $((b + 4 * s)) 0xb850; done
		for s in 0 1 2 3 4 5; do set_reg $((b + 0x84 + 4 * s)) 0x530053; done
	done
	CMDLINE="zboot.rescue=1 zboot.wdt=pet zboot.muic=usb zboot.thermal=off"
}
set_reg() { echo $(($2)) > "$T/mem/$(hex "$1")"; }

# run <script> <seconds>: source it the way init does, stop it after a while
run() {
	sed -e "s#/lib/modules/zboot#$T/lib/modules/zboot#g" -e "s#/run/#$T/run/#g" \
		-e "s#/sys/bus/platform#$T/sys/bus/platform#g" -e "s#> /dev/kmsg#>> $T/kmsg#g" \
		-e "s#/dev/ttyGS0#$T/ttyGS0#g" -e "s#/bin/zthermal#$T/zthermal#g" "$HERE/initramfs/$1" > "$T/script"
	cat > "$T/main" <<-'EOF'
		log() { echo "$*" >> "$T/log"; }
		arg() { echo "$CMDLINE" | sed -n "s/.*\b$1=\([^ ]*\).*/\1/p"; }
		devmem() {
			a=$(printf '0x%08x' $(($1)))
			tail -n 1 "$T/kmsg" >> "$T/said"	# what the log said last
			if [ $# -ge 3 ]; then
				echo "$a $(printf '0x%x' $(($3)))" >> "$T/writes"; echo $(($3)) > "$T/mem/$a"
			else
				echo "$a" >> "$T/reads"
				printf '0x%08X\n' "$(cat "$T/mem/$a" 2>/dev/null || echo 0)"
			fi
		}
		insmod() { echo "${1##*/}" >> "$T/insmod"; }
		i2cget() {	# -y bus addr reg
			if [ "$3-$4" = 0x25-0x02 ]; then
				if [ -e "$T/answer" ]; then rm "$T/answer"; echo 0x80; else echo 0x00; fi
			elif [ -e "$T/i2c/$3-$4" ]; then cat "$T/i2c/$3-$4"
			elif [ -e "$T/i2c/0x66-0x00" ]; then echo 0x00
			else echo "Error: Read failed" >&2; return 2; fi
		}
		i2cset() { echo "$3 $4 $5" >> "$T/i2cwrites"; [ "$4" = 0x41 ] && : > "$T/answer"; return 0; }
		i2ctransfer() {
			case $3 in
			w1@0x25) echo "0x05 $(cat "$T/ctrl1")" ;;
			*) shift 2; echo "$*" >> "$T/i2cwrites"; [ "$3" = 0x06 ] && echo "$4" > "$T/ctrl1"; return 0 ;;
			esac
		}
		. "$T/script"
		wait
	EOF
	T=$T CMDLINE=$CMDLINE timeout "$2" setsid "${SH:-sh}" "$T/main" > "$T/out" 2>&1
	# timeout ends the shell; its background loops belong to the same session
	pkill -f "$T/main" 2>/dev/null
	grep -vE 'Terminated' "$T/out" | head -5
}

only_writes() {	# only_writes <allowed address>...
	bad=$(cut -d' ' -f1 "$T/writes" | sort -u | grep -vxF "$(printf '%s\n' "$@")")
	[ -z "$bad" ] && say ok "registers written only where expected" || say FAIL "unexpected writes: $bad"
}

# All phones run at the same time, each in its own folder; then they are read.
phone normal; run pre-usb.sh 3 &
phone fsys0a-off; set_reg 0x15862204 0; run pre-usb.sh 2 &
phone gate-off; set_reg 0x1a242064 0x100000; run pre-usb.sh 2 &
phone usi3-off; set_reg 0x15c02088 0x100000; run pre-usb.sh 2 &
phone no-chip; rm "$T/i2c/0x66-0x00"; run pre-usb.sh 2 &
phone no-muic; CMDLINE="zboot.rescue=1"; run pre-usb.sh 3 &
# the serial port is there; a shell on it ends at once, because this one is empty
phone serial-start; ln -s /dev/null "$T/ttyGS0"; run pre-usb.sh 4 &
phone serial-rescue; ln -s /dev/null "$T/ttyGS0"; : > "$T/run/zboot.hold"; run pre-usb.sh 4 &
phone serial-later; { sleep 2; : > "$T/run/zboot.hold"; ln -s /dev/null "$T/ttyGS0"; } & run pre-usb.sh 5 &
phone wdt; run wdt-pet.sh 7 &
phone wdt-stop; : > "$T/run/zboot.nopet"; run wdt-pet.sh 2 &
phone wdt-none; set_reg 0x10050000 0; run wdt-pet.sh 2 &
phone hot-ok; CMDLINE="zboot.rescue=1"; run wdt-pet.sh 4 &
phone hot-uncal; CMDLINE="zboot.rescue=1"
for s in 0 1 2 3 4 5 6 7 8 9 10; do set_reg $((0x10090000 + 4 * s)) 0; done
run wdt-pet.sh 4 &
phone hot-gated; CMDLINE="zboot.rescue=1"; set_reg 0x1002204c 0x100000; run wdt-pet.sh 4 &
wait

echo "== USB, phone as the S10 5G is found"; T=$ALL/normal
[ "$(tr '\n' ' ' < "$T/insmod")" = "phy-exynos5-usbdrd.ko dwc3.ko dwc3-exynos.ko i2c-exynos5.ko " ] &&
	say ok "four drivers, in order" || say FAIL "drivers: $(tr '\n' ' ' < "$T/insmod")"
only_writes 0x15c22030 0x15c30180 0x15c301a0 0x15c30188 0x15c301a8 0x15d600c4
[ "$(sort "$T/writes" | tr '\n' ';')" = "0x15c22030 0x4;0x15c30180 0x2;0x15c30188 0x11111110;0x15c301a0 0x2;0x15c301a8 0x11111110;0x15d600c4 0x0;" ] &&
	say ok "I2C pins: only their own bits change" || say FAIL "$(cat "$T/writes")"
[ "$(cat "$T/ctrl1")" = 0x09 ] && say ok "USB switch set to 0x09" || say FAIL "USB switch: $(cat "$T/ctrl1")"
[ -s "$T/i2cwrites" ] && [ -z "$(grep -vE '^(0x25 0x(21|41)|w3@0x25 0x21 0x06 0x09)' "$T/i2cwrites")" ] &&
	say ok "no charger or battery register written" || say FAIL "$(cat "$T/i2cwrites")"

[ "$(grep -c '^zboot| rd ' "$T/said")" -ge 20 ] && ! grep -v '^zboot| ' "$T/said" | grep -q . &&
	say ok "each step is in the kernel log before it is taken" || say FAIL "$(head -3 "$T/said")"

echo "== USB block powered off"; T=$ALL/fsys0a-off
[ ! -s "$T/insmod" ] && [ ! -s "$T/writes" ] && say ok "nothing loaded or written" || say FAIL "$(cat "$T/insmod" "$T/writes")"
[ -s "$T/reads" ] && ! grep -qE '^0x10[abc]' "$T/reads" && say ok "the unpowered block is not read" || say FAIL "read the unpowered block"

echo "== USB clock gate off"; T=$ALL/gate-off
[ -s "$T/reads" ] && [ ! -s "$T/insmod" ] && ! grep -qE '^0x10[abc]' "$T/reads" && say ok "nothing loaded, block not read" || say FAIL "$(cat "$T/insmod")"

echo "== charger chip's bus gated off"; T=$ALL/usi3-off
grep -q dwc3.ko "$T/insmod" && ! grep -q i2c-exynos5 "$T/insmod" && say ok "bus driver not loaded" || say FAIL "$(cat "$T/insmod")"
[ ! -s "$T/writes" ] && [ ! -s "$T/i2cwrites" ] && say ok "nothing written" || say FAIL "$(cat "$T/writes")"
grep -qE '^0x15d600c4' "$T/reads" && say FAIL "read the gated bus" || say ok "the gated bus is not read"

echo "== no MAX77705 answering"; T=$ALL/no-chip
grep -q i2c-exynos5 "$T/insmod" && [ ! -s "$T/i2cwrites" ] && say ok "nothing sent on the bus" || say FAIL "$(cat "$T/i2cwrites")"

echo "== switch not asked for"; T=$ALL/no-muic
[ -s "$T/i2cwrites" ] && [ "$(cat "$T/ctrl1")" = 0x3f ] && say ok "switch only read" || say FAIL "switch: $(cat "$T/ctrl1")"

echo "== shell on the serial port"
T=$ALL/serial-start
grep -q "usb-watch 2" "$T/log" && ! grep -q "serial: shell" "$T/log" && say ok "a usual start leaves the port closed" || say FAIL "$(cat "$T/log")"
for p in serial-rescue serial-later; do
	T=$ALL/$p
	[ "$(grep -c "serial: shell on" "$T/log")" = 1 ] && say ok "$p: opened once the phone stays in the rescue shell" || say FAIL "$p: $(cat "$T/log")"
done

echo "== watchdog"; T=$ALL/wdt
[ "$(sort "$T/writes" | uniq -c | tr -s ' ')" = " 2 0x10050008 0x5cfd" ] &&
	say ok "reloaded twice in 7 s, nothing else written" || say FAIL "$(cat "$T/writes")"
T=$ALL/wdt-stop
[ ! -s "$T/writes" ] && grep -q 'reset in 30 s' "$T/log" && say ok "nopet stops the reloads" || say FAIL "$(cat "$T/log")"
T=$ALL/wdt-none
[ ! -s "$T/writes" ] && grep -q 'leaving it alone' "$T/log" && say ok "a watchdog that is not running is left alone" || say FAIL "$(cat "$T/writes")"

echo "== temperature guard"; T=$ALL/hot-ok
[ -s "$T/guard" ] && grep -q 'sensors in C: 40 40 40 40 40 40 40 40 40 40 40 40 40 40 40 40 40$' "$T/log" &&
	say ok "starts when 17 sensors read 40 C" || say FAIL "$(cat "$T/log")"
T=$ALL/hot-uncal
[ ! -e "$T/guard" ] && grep -q 'guard left off' "$T/log" && say ok "stays off without calibration ($(sed -n 's/.*in C: \([^ ]*\).*/\1/p' "$T/log") C)" || say FAIL "$(cat "$T/log")"
T=$ALL/hot-gated
[ ! -e "$T/guard" ] && ! grep -qE '^0x100[9a]' "$T/reads" && say ok "sensors without a clock are not read" || say FAIL "$(cat "$T/log")"

[ $fails = 0 ] && echo "STARTUP_OK" || { echo "$fails failed"; exit 1; }
