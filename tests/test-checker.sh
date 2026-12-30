#!/bin/bash
# Make sure check-boot-f62.py refuses bad images. Needs a finished build in the
# work folder and an image made from it.
#
#   tests/test-checker.sh [--storage | --touch | --ztos] <image> <the boot.img it was made from> [words]
#
# Each case spoils one thing in a private copy of the build. The checker must
# stop there with the words that name it. The untouched copy must pass, or stop
# with [words] when the build is a trial one.
set -u
export LC_ALL=C
STORAGE= TOUCH= ZTOS= KIND= BUILD=
case ${1:-} in
--storage) STORAGE=1 BUILD=/storage ;;
--touch) TOUCH=1 BUILD=/touch ;;
--ztos) STORAGE=1 TOUCH=1 ZTOS=1 BUILD=/ztos-boot ;;
esac
[ -z "$BUILD" ] || { KIND=$1; shift; }
PORT=$(cd "$(dirname "$0")/.." && pwd)
WORK=${WORK:-$HOME/ztos-f62/build$BUILD}
IMG=$(realpath "$1") REF=$(realpath "$2") UNTOUCHED=${3:-CHECK_OK}
ALL=$(mktemp -d "$WORK/checker.XXXXXX")
trap 'rm -rf "$ALL"' EXIT
# each case reads both; from a Windows folder that can fail for want of memory when much else runs
cp "$IMG" "$ALL/image" && cp "$REF" "$ALL/reference" || exit 1
IMG=$ALL/image REF=$ALL/reference
K=linux-7.3.7/out-f62

# --- ways to spoil something: $I the image, $W the build, $S the loader's folder ----
edit_image() {	# edit_image <python on h (header fields) and parts>: the id stays right
	python3 -I - "$PORT/scripts/mkboot-v2.py" "$I" "$1" <<-'EOF'
		import importlib.util, sys
		from pathlib import Path
		sys.dont_write_bytecode = True
		spec = importlib.util.spec_from_file_location("mk", sys.argv[1])
		mk = importlib.util.module_from_spec(spec)
		spec.loader.exec_module(mk)
		p = Path(sys.argv[2])
		h, parts = mk.parse(p.read_bytes(), "image")
		exec(sys.argv[3])
		p.write_bytes(mk.build(h, parts))
	EOF
}
edit_dtb() {	# edit_dtb <fdtput arguments>: in the loader's copy and in the image too
	cp "$S/blob/dtb" "$S/old"
	fdtput "$@" 2>/dev/null
	python3 -I - "$S" <<-'EOF' || return 1
		import sys
		from pathlib import Path
		d = Path(sys.argv[1])
		old, new, u = (d / "old").read_bytes(), (d / "blob/dtb").read_bytes(), (d / "uniLoader").read_bytes()
		at = u.find(old)
		assert old != new and at > 0
		(d / "uniLoader").write_bytes(u[:at] + new + u[at + len(new):])
	EOF
	python3 -I "$PORT/scripts/mkboot-v2.py" --ref "$REF" --kernel "$S/uniLoader" -o "$I" > /dev/null
}
edit_kernel() {	# edit_kernel <old> <new>: same length, in all three copies of the kernel
	python3 -I - "$1" "$2" "$W/$K/arch/arm64/boot/Image" "$S/blob/Image" "$S/uniLoader" <<-'EOF' || return 1
		import sys
		from pathlib import Path
		old, new = sys.argv[1].encode(), sys.argv[2].encode()
		for p in map(Path, sys.argv[3:]):
		    d = p.read_bytes()	# spaces: the shell takes the tabs away
		    assert len(old) == len(new) and old in d
		    p.write_bytes(d.replace(old, new))
	EOF
	python3 -I "$PORT/scripts/mkboot-v2.py" --ref "$REF" --kernel "$S/uniLoader" -o "$I" > /dev/null
}
swap_file() {	# swap_file <path in the phone> <new file>: only in the list of sources
	sed -i "s#^file $1 [^ ]* #file $1 $2 #" "$W/initramfs/list"
}

untouched()    { :; }
flipped_byte() { printf '\x5a' | dd of="$I" bs=1 seek=5000000 conv=notrunc status=none; }
too_big()      { truncate -s 61865985 "$I"; }
address()      { edit_image 'h["kernel_addr"] += 0x1000'; }
boot_line()    { edit_image 'h["cmdline"] = b"other".ljust(512, b"\0")'; }
ramdisk()      { edit_image 'r = parts["ramdisk"]; parts["ramdisk"] = bytes([r[0] ^ 1]) + r[1:]'; }
phone_dtb()    { edit_image 'd = parts["dtb"]; parts["dtb"] = d[:-1] + bytes([d[-1] ^ 1])'; }
other_loader() { edit_image 'parts["kernel"] += b"\0"'; }
old_kernel()   { printf '\0' >> "$W/$K/arch/arm64/boot/Image"; }
overlap()      { edit_dtb -t x "$S/blob/dtb" /reserved-memory/el2-code@87000000 reg 0 90000000 200000; }
no_memory()    { edit_dtb -t x "$S/blob/dtb" /memory@80000000 reg 0 80000000 8000000; }
screen()       { edit_dtb -t x "$S/blob/dtb" /chosen/framebuffer@ca000000 width 5a0; }
storage_on()   { edit_dtb -t s "$S/blob/dtb" /soc@0/ufs@13d60000 status okay; }
storage_off()  { edit_dtb -t s "$S/blob/dtb" /soc@0/ufs@13d60000 status disabled; }
charger_chip() { edit_dtb -c "$S/blob/dtb" /soc@0/i2c@15d60000/charger@66; }
storage_code() { echo CONFIG_SCSI=y >> "$W/$K/.config"; }
power_code()   { echo CONFIG_REGULATOR_S2MPS11=y >> "$W/$K/.config"; }
other_disks()  { echo CONFIG_MMC=y >> "$W/$K/.config"; }
raw_access()   { echo CONFIG_SCSI_UFS_BSG=y >> "$W/$K/.config"; }
no_guard()     { sed -i '/CONFIG_SCSI_UFSHCD_READ_ONLY=y/d' "$W/$K/.config"; }
guard_lost()   { edit_kernel 'read-only: refused SCSI command' 'read-only: refused XXXX command'; }
old_zufs()     { (cat "$PORT/initramfs/zufs.sh"; echo '# newer') > "$W/new"; swap_file /bin/zufs "$W/new"; }
touch_off()    { edit_dtb -t s "$S/blob/dtb" /soc@0/i2c@104b0000 status disabled; }
touch_supply() { edit_dtb -t x "$S/blob/dtb" /soc@0/i2c@104b0000/touchscreen@48 avdd-supply 1; }
second_chip()  { edit_dtb -c "$S/blob/dtb" /soc@0/i2c@104b0000/other@49; }
old_zpower()   { (cat "$PORT/initramfs/zpower.sh"; echo '# newer') > "$W/new"; swap_file /bin/zpower "$W/new"; }
no_hold()      { sed -i '/ \/etc\/zboot\/pre-usb-common /d; s#pre-usb-touch.sh#pre-usb.sh#' "$W/initramfs/list"; }
charging()     { sed -i 's/^\(CONFIG_CMDLINE=".*\)"$/\1 zboot.chg=1"/' "$W/$K/.config"; }
window_on()    { echo CONFIG_SCSI_UFSHCD_WRITE_WINDOW=y >> "$W/$K/.config"; }
window_off()   { sed -i '/CONFIG_SCSI_UFSHCD_WRITE_WINDOW=y/d' "$W/$K/.config"; }
window_lost()  { edit_kernel 'may be written, nothing else' 'may be XXXXXXX, nothing else'; }
shell_only()   { sed -i 's/^\(CONFIG_CMDLINE=".*\)"$/\1 zboot.rescue=1"/' "$W/$K/.config"; }
no_shell()     { sed -i 's/ zboot.rescue=1//' "$W/$K/.config"; }
more_memory()  { edit_dtb -t x "$S/blob/dtb" /memory@80000000 reg 0 80000000 3ab00000 0 c0000000 20000000 0 e1900000 1e700000; }
less_memory()  { edit_dtb -t x "$S/blob/dtb" /memory@80000000 reg 0 80000000 3ab00000 0 c0000000 20000000; }
modem_open()   { edit_dtb -r "$S/blob/dtb" /reserved-memory/modem-if@f0000000; }
short_area()   { edit_dtb -t x "$S/blob/dtb" /reserved-memory/dss@fd900000 reg 0 fd900000 2600000; }
other_reset()  { edit_dtb -t x "$S/blob/dtb" /restart offset 400; }
other_mode()   { edit_dtb -t x "$S/blob/dtb" /soc@0/system-controller@15860000/reboot-mode mode-recovery 12345671; }
old_pre_root() { (cat "$PORT/initramfs/pre-root.sh"; echo '# newer') > "$W/new"; swap_file /etc/zboot/pre-root "$W/new"; }
no_handover()  { sed -i '/ \/etc\/zboot\/pre-switch /d' "$W/initramfs/list"; }
speed_table()  { edit_dtb -t x "$S/blob/dtb" /firmware/power-management/dvfs ztos,fvmap 28000; }
speed_way()    { edit_dtb -t x "$S/blob/dtb" /firmware/power-management/dvfs ztos,acpm-channel 1; }
speed_memory() { edit_dtb -t x "$S/blob/dtb" /soc@0/sram@2039000 reg 2030000 30000; }
speed_box()    { edit_dtb -t x "$S/blob/dtb" /soc@0/mailbox@15900000 reg 15910000 1000; }
speed_taken()  { edit_dtb -t s "$S/blob/dtb" /soc@0/sram@2039000 compatible mmio-sram; }
speed_pll()    { edit_dtb -t x "$S/blob/dtb" /firmware/power-management/dvfs/big ztos,pll 1d030120; }
speed_other()  { echo CONFIG_CPUFREQ_DT=m >> "$W/$K/.config"; }
speed_on()     { echo CONFIG_CPU_FREQ=y >> "$W/$K/.config"; }
speed_off()    { sed -i '/^CONFIG_CPU_FREQ=y$/d' "$W/$K/.config"; }
speed_gone()   { sed -i '/ \/lib\/modules\/zboot\/speed\/acpm-protocol.ko /d' "$W/initramfs/list"; }
battery_gone() { sed -i '/ \/lib\/modules\/zboot\/battery\/f62_battery.ko /d' "$W/initramfs/list"; }
chip_place()   { edit_dtb -t x "$S/blob/dtb" /soc@0/gpu@18500000 reg 13900000 5000; }
chip_power()   { edit_dtb -t x "$S/blob/dtb" /soc@0/gpu@18500000 samsung,pmu-syscon $(fdtget -t x "$S/blob/dtb" /soc@0/gpu@18500000 samsung,pmu-syscon | cut -d' ' -f1) 2004; }
chip_off()     { edit_dtb -t s "$S/blob/dtb" /soc@0/gpu@18500000 status disabled; }
screen_place() { edit_dtb -t x "$S/blob/dtb" /soc@0/display@19030000 reg 19040000 10000 19070000 7000 19080000 100; }
graphics_gone() { sed -i '/ \/lib\/modules\/zboot\/graphics\/f62_display.ko /d' "$W/initramfs/list"; }
radio_off()    { edit_dtb -t s "$S/blob/dtb" /soc@0/pcie@13ed0000 status disabled; }
radio_place()  { edit_dtb -t x "$S/blob/dtb" /soc@0/pcie@13ed0000 reg 13ed0000 1000 13ef0000 1000 13ee0000 1fc 13f00000 1000 13ffe000 2000; }
radio_pin()    { set -- /soc@0/usi@108400c0/serial@10840000/bluetooth shutdown-gpios; edit_dtb -t x "$S/blob/dtb" $* $(fdtget -t x "$S/blob/dtb" $* | cut -d' ' -f1) 1 0; }
radio_land()   { edit_dtb -d "$S/blob/dtb" /soc@0/pcie@13ed0000/pcie@0,0/wifi@0,0 brcm,ccode-map-trivial; }
wifi_gone()    { sed -i '/ \/lib\/modules\/zboot\/wifi\/brcmfmac-wcc.ko /d' "$W/initramfs/list"; }
bluetooth_gone() { sed -i '/ \/lib\/modules\/zboot\/bluetooth\/btbcm.ko /d' "$W/initramfs/list"; }
no_files()     { head -c 100000 /dev/urandom > "$W/$K/usr/initramfs_inc_data"; }
missing_file() { sed -i '/ \/etc\/zboot\/pre-usb /d' "$W/initramfs/list"; }
old_file()     { (cat "$PORT/initramfs/pre-usb.sh"; echo '# newer') > "$W/new"; swap_file /etc/zboot/pre-usb "$W/new"; }

cases=(
	"untouched|$UNTOUCHED"
	"flipped_byte|the id in the header does not match the content"
	"too_big|61865985 bytes, BOOT has 61865984"
	"address|header fields changed: ['kernel_addr']"
	"boot_line|header fields changed: ['cmdline']"
	"ramdisk|a part other than the kernel changed"
	"phone_dtb|a part other than the kernel changed"
	"other_loader|the kernel slot is not the uniLoader"
	"old_kernel|stale kernel in the loader"
	"overlap|kernel overlaps ['el2-code@87000000']"
	"no_memory|is outside"
	"screen|loader and kernel disagree on the screen"
	"charger_chip|a chip is described on the charger's bus"
	"power_code|built in: ['REGULATOR_S2MPS11']"
	"charging|command line:"
	"no_files|the kernel does not carry the startup files"
	"missing_file|startup files differ: ['/etc/zboot/pre-usb']"
	"old_file|the kernel carries an older ['/etc/zboot/pre-usb']"
)
if [ -n "$STORAGE" ]; then
	cases+=(
		"storage_off|unexpected: ['ufs@13d60000']"
		"other_disks|built in: ['MMC']"
		"raw_access|built in: ['SCSI_UFS_BSG']"
		"no_guard|switched off: ['SCSI_UFSHCD_READ_ONLY']"
		"guard_lost|the guard is not in the compiled kernel"
		"old_zufs|the kernel carries an older ['/bin/zufs']"
	)
else
	cases+=(
		"storage_on|unexpected: ['ufs@13d60000']"
		"storage_code|built in: ['SCSI']"
	)
fi
[ -z "$TOUCH" ] || cases+=(
	"touch_off|unexpected: ['i2c@104b0000']"
	"touch_supply|the kernel would switch ['avdd-supply']"
	"second_chip|on the touchscreen's bus: ['other@49', 'touchscreen@48']"
	"old_zpower|the kernel carries an older ['/bin/zpower']"
	"no_hold|startup files differ: ['/etc/zboot/pre-usb-common']"
)
if [ -n "$ZTOS" ]; then
	cases+=(
		"window_off|write window in the settings: False"
		"window_lost|write window in the settings: True"
		"shell_only|command line:"
		"less_memory|memory banks:"
		"modem_open|Linux would use ['modem_if', 'cp_ram_logging']"
		"short_area|Linux would use ['debug_snapshot']"
		"other_reset|restart: {'regmap'"
		"other_mode|restart: {'regmap'"
		"old_pre_root|the kernel carries an older ['/etc/zboot/pre-root']"
		"no_handover|startup files differ: ['/etc/zboot/pre-switch']"
		"speed_table|power firmware: {"
		"speed_way|power firmware: {"
		"speed_memory|power firmware: {"
		"speed_box|power firmware: {"
		"speed_taken|power firmware: {"
		"speed_pll|groups of cores: {"
		"speed_other|CPU_FREQ or another driver for it: ['CPUFREQ_DT']"
		"speed_off|CPU_FREQ or another driver for it: []"
		"speed_gone|startup files differ: ['/lib/modules/zboot/speed/acpm-protocol.ko']"
		"battery_gone|startup files differ: ['/lib/modules/zboot/battery/f62_battery.ko']"
		"chip_place|graphics: {"
		"chip_power|graphics: {"
		"chip_off|unexpected: ['gpu@18500000']"
		"screen_place|graphics: {"
		"graphics_gone|startup files differ: ['/lib/modules/zboot/graphics/f62_display.ko']"
		"radio_off|unexpected: ['pcie@13ed0000']"
		"radio_place|radio chip: {"
		"radio_pin|'on': ['gpm8-1']"
		"radio_land|countries: []"
		"wifi_gone|startup files differ: ['/lib/modules/zboot/wifi/brcmfmac-wcc.ko']"
		"bluetooth_gone|startup files differ: ['/lib/modules/zboot/bluetooth/btbcm.ko']"
	)
else
	cases+=(
		"speed_on|CPU_FREQ or another driver for it: []"
		"window_on|write window in the settings: True"
		"no_shell|command line:"
		"more_memory|memory banks:"
	)
fi

try() {	# try <case> <words>
	W=$ALL/$1/work S=$ALL/$1/work/uniloader-stage I=$ALL/$1/image
	mkdir -p "$W/$K/arch/arm64/boot" "$W/$K/usr" "$W/$K/include/config" "$W/initramfs" "$S"
	# only the files the checker reads
	cp -r "$WORK/uniloader-stage/blob" "$WORK/uniloader-stage/"{uniLoader,uniLoader.o,.config} "$S/"
	cp "$WORK/$K/arch/arm64/boot/Image" "$W/$K/arch/arm64/boot/"
	cp "$WORK/$K/.config" "$W/$K/"
	cp "$WORK/$K/usr/initramfs_inc_data" "$W/$K/usr/"
	cp "$WORK/$K/include/config/kernel.release" "$W/$K/include/config/"
	cp "$WORK/initramfs/list" "$W/initramfs/"
	cp "$IMG" "$I"
	"$1" || { echo "FAIL   $1: could not be prepared"; return 1; }
	local out rc last
	out=$(python3 -I "$PORT/scripts/check-boot-f62.py" $KIND --image "$I" --ref "$REF" --work "$W" --port "$PORT" 2>&1)
	rc=$?
	last=${out##*$'\n'}
	rm -rf "${ALL:?}/$1"
	if [[ $last == *"$2"* ]] && { [ $rc -ne 0 ] || [ "$2" = CHECK_OK ]; }; then
		echo "ok     $1: ${last#check-boot-f62: FAIL: }"
	else
		echo "FAIL   $1: expected '$2', got ($rc): $last"
		return 1
	fi
}

fail=0 n=0
for c in "${cases[@]}"; do
	[ $((n += 1)) -le 8 ] || wait -n || fail=1	# eight at a time
	try "${c%%|*}" "${c#*|}" &
done
for j in $(jobs -p); do wait "$j" || fail=1; done
[ $fail = 0 ] && echo "CHECKER_OK (${#cases[@]} cases)" || { echo "the checker missed something"; exit 1; }
