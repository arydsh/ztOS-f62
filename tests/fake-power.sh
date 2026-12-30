# A stand-in for the F62's registers, its power processor (APM) and its power
# chip. test-power.sh puts it in front of zpower on the PC, run-emulator.py
# --touch in front of zpower and ztouch in the emulated phone. Defines devmem.
#
# $SIM holds one file per register, named by its address in decimal; what is not
# there reads as 0. chip.88, chip.89 and chip.96 are the power chip's 0x58, 0x59
# and 0x60. log gets every access (r, w) and every message (m).
#
# Files that make things go wrong:
#   dead        the APM never answers; with a number in it, after so many messages
#   error.88    it reports error 2 for a change of 0x58, and changes nothing
#   ignored.88  it reports success, and changes nothing
#   shifted.88  the change also moves the voltage by one step

SIM=${SIM:-/run/sim}

# In a subshell, so that no variable of the tested script is touched.
devmem() (
	a=$(($1)) r=0
	if [ -z "$3" ]; then
		echo "r $a" >> "$SIM/log"
		[ ! -e "$SIM/$a" ] || read -r r < "$SIM/$a"
		printf '0x%08X\n' "$r"
		exit
	fi
	echo "w $a $(($3))" >> "$SIM/log"
	echo $(($3)) > "$SIM/$a"
	[ $a -ne $((0x15900008)) ] || apm $(($3))
)

SRAM_AT=$((0x02039000))
get() { w=0; [ ! -e "$SIM/$((SRAM_AT + $1))" ] || read -r w < "$SIM/$((SRAM_AT + $1))"; }
put() { echo $(($2)) > "$SIM/$((SRAM_AT + $1))"; }

# As it might be found on the phone: nine channels, the power chip's not at its
# own number, both queues near their end, both supplies off with Samsung's
# voltages, the vibration motor off.
fake_start() {
	rm -rf "$SIM"
	mkdir -p "$SIM"
	put 0x7008 0x7400
	put 0x7018 9
	for i in 0 1 2 3 4 5 6 7 8; do
		put $((0x7400 + 72 * i)) $((i + 10))
	done
	e=$((0x7400 + 72 * 3))
	put $e 2
	put $((e + 16)) 0x8000; put $((e + 20)) 0x8004; put $((e + 24)) 0x8100	# to the APM
	put $((e + 40)) 0x8008; put $((e + 44)) 0x800c; put $((e + 48)) 0x8300	# from it
	put $((e + 52)) 16; put $((e + 56)) 16
	put 0x8000 14; put 0x8004 14; put 0x8008 15; put 0x800c 15
	echo $((0x2c)) > "$SIM/chip.88"
	echo $((0x30)) > "$SIM/chip.89"
	echo $((0x3c)) > "$SIM/chip.96"
	: > "$SIM/log"
}

apm() {	# the doorbell rang: answer all there is
	[ "$1" -eq $((1 << 18)) ] || { echo "x wrong ring $1" >> "$SIM/log"; return; }
	if [ -e "$SIM/dead" ]; then
		read -r left < "$SIM/dead"
		[ "${left:-0}" -gt 0 ] || return
		echo $((left - 1)) > "$SIM/dead"
	fi
	get 0x8000; rear=$w
	get 0x8004; front=$w
	while [ "$rear" -ne "$front" ]; do
		get $((0x8100 + 16 * rear)); w0=$w
		get $((0x8104 + 16 * rear)); w1=$w
		rear=$(((rear + 1) % 16))
		put 0x8000 $rear
		answer
	done
	echo 4 > "$SIM/$((0x15900028))"	# INTSR1
}

answer() {	# one message
	reg=$((w0 & 255)) func=$((w1 & 255)) val=$(((w1 >> 8) & 255)) mask=$(((w1 >> 16) & 255)) code=0
	printf 'm %d 0x%02x 0x%02x 0x%02x\n' $func $reg $val $mask >> "$SIM/log"
	old=0
	[ ! -e "$SIM/chip.$reg" ] || read -r old < "$SIM/chip.$reg"
	if [ $(((w0 >> 8) & 255)) -ne 1 ]; then	# not the power chip on speedy 0
		code=1
	elif [ $func -eq 0 ]; then
		val=$old
	elif [ -e "$SIM/error.$reg" ]; then
		code=2
	elif [ $func -eq 2 ] && [ ! -e "$SIM/ignored.$reg" ]; then
		new=$(((old & ~mask) | (val & mask)))
		[ ! -e "$SIM/shifted.$reg" ] || new=$((new ^ 1))
		echo $new > "$SIM/chip.$reg"
		supplied
	fi
	get 0x800c; at=$w
	put $((0x8300 + 16 * at)) $w0
	put $((0x8304 + 16 * at)) $((func | val << 8 | code << 24))
	put 0x800c $(((at + 1) % 16))
}

supplied() {	# in the emulated phone: the touch chip lives while both supplies are on
	[ -w /sys/module/i2c_exynos5/parameters/power ] || return
	read -r p < "$SIM/chip.88"
	read -r q < "$SIM/chip.89"
	if [ $((p >> 6)) -ne 0 ] && [ $((q >> 6)) -ne 0 ]; then p=1; else p=0; fi
	echo $p > /sys/module/i2c_exynos5/parameters/power
}
