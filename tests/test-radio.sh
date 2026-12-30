#!/bin/bash
# Test f62-wifi and f62-bluetooth, which load the drivers for the two halves of the radio
# chip: in which order, with whose firmware and which address, and what they do when the chip
# does not answer. Their places are made here; insmod, btmgmt, iw and the like only do as if.
#
#   test-radio.sh        (in WSL)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d)
trap 'rm -rf "${W:?}"' EXIT
n=0
ok() { n=$((n + 1)); echo "  ok: $*"; }
die() { echo "FAILED: $*" >&2; tail -n 20 "$W/log" "$W/done" "$W/out" >&2 || true; exit 1; }

# every absolute path they use, below $W, their patience shorter, a log that keeps what it is
# told, and what they write into /sys goes to "put", which does what the kernel would
mkdir -p "$W/bin" "$W/dev"
ln -s /dev/null "$W/dev/null"
touch "$W"/{log,done,out}
for f in sbin/f62-wifi sbin/f62-bluetooth lib/zboot/try.sh; do
	sed -E "s#/usr/local/lib/zboot/#$W/#; s#/usr/local/sbin/#$W/bin/#; s#=/usr/lib/firmware/#=$W/firmware/#
		s#echo ([^>]*) > (\"?(/sys|\\\$P|\\\$CHIP|\\\$port)/[^ ;&]*)#put \1 \2#g
		s#(^|[^\#[:alnum:]_.}/-])/(etc|run|var|proc|sys|dev)/#\1$W/\2/#g
		s/left=300/left=33/; s/-le 295/-le 28/; s/await (10|20|40) /await 1 /g; s/sleep 3$/sleep 0.1/; s#> $W/dev/kmsg#>> $W/log#" \
		"$PORT/ztos/samsung-f62/overlay/usr/local/$f" > "$W/${f##*/}"
	! sed 1d "$W/${f##*/}" | grep -v '^#' | grep -oE '(^|[^[:alnum:]_.}])/(etc|run|var|proc|sys|dev|usr/l[a-z]*)/' || die "a path is still the real one"
done
[ "$(grep -c 'put ' "$W/f62-wifi") $(grep -c 'put ' "$W/f62-bluetooth")" = "3 1" ] || die "what goes to the kernel is not where this test looks for it"
[ "$(grep -c 'left=33\|-le 28' "$W/f62-wifi") $(grep -o 'await 1 ' "$W/f62-bluetooth" | wc -l)" = "2 4" ] || die "their patience is not where this test looks for it"

# what is wrong is a file in $W/wrong. The PCI half of the chip is $W/bin/chip
C=${W:?}/sys/bus/pci/devices/0000:01:00.0
cat > "$W/bin/chip" <<-END	# the chip answers on the link
	#!/bin/sh
	[ ! -e "$W/wrong/link" ] || exit 0
	mkdir -p "$C"
	[ ! -e "$W/wrong/driver" ] || exit 0
	ln -s "$W/sys/bus/pci/drivers/brcmfmac" "$C/driver"
	[ -e "$W/wrong/firmware" ] || { mkdir -p "$C/net/wlp1s0" "$W/sys/class/net/wlp1s0"
		sed -n 's/^MACAddress=02/02/p' "$W/run/systemd/network/10-f62-wifi.link" > "$W/sys/class/net/wlp1s0/address"; }
END
cat > "$W/bin/put" <<-END
	#!/bin/sh
	echo "\$1 > \${2##*/}" >> "$W/done"
	case \$2 in
	*/brcmfmac/unbind) [ "\$1" = 0000:01:00.0 ] && rm "$C/driver" && rm -rf "$C/net" ;;
	*/remove) [ ! -e "$C/driver" ] && rm -r "$C" ;;
	*/relink) [ ! -e "$W/wrong/link" ] && [ ! -e "$C" ] ;;
	*/rescan) [ -e "$W/wrong/again" ] || rm -f "$W/wrong/driver" "$W/wrong/firmware"; chip ;;
	*/power/control) [ ! -e "$W/sys/module/hci_uart" ] ;;
	*) exit 9 ;;
	esac
END
cat > "$W/bin/insmod" <<-END
	#!/bin/sh
	echo "\$*" | sed 's#.*/##' >> "$W/done"
	m=\$(basename "\$1" .ko)
	[ ! -e "$W/wrong/insmod-\$m" ] || exit 1
	mkdir -p "$W/sys/module/\$(echo "\$m" | tr - _)/parameters"
	case "\$m \${2:-}" in
	"brcmfmac feature_disable=0x10") echo unknown > "$W/sys/module/brcmfmac/parameters/otp_module" ;;
	"pcie-exynos9820 dry=1") echo "[    9.1] pcie-exynos9820 13ed0000.pcie: dry: 21 writes logged, none made" >> "$W/log" ;;
	"pcie-exynos9820 dry=0")
		grep -q reload "$W/done" || exit 9	# too late to have an address of its own
		[ -e "$W/wrong/link" ] || cat "$W/module" > "$W/sys/module/brcmfmac/parameters/otp_module"
		chip ;;
	"samsung_tty ") [ -e "$W/wrong/port" ] || mkdir -p "$W/sys/bus/serial/devices/serial0-0" ;;
	"hci_uart ") [ -e "$W/wrong/silent" ] || { mkdir -p "$W/sys/class/bluetooth/hci0"; cat "$W/begins" > "$W/hci"; } ;;
	esac
END
cat > "$W/bin/rmmod" <<-END
	#!/bin/sh
	echo "-\$1" >> "$W/done"
	rm -r "$W/sys/module/\${1:?}"
END
cat > "$W/bin/udevadm" <<-END
	#!/bin/sh
	echo "udev \$*" >> "$W/done"
END
cat > "$W/bin/iw" <<-END
	#!/bin/sh
	case "\$*" in
	"reg set "*) echo "country \$3" >> "$W/done"; echo "\$3" > "$W/land" ;;
	"reg get") printf 'global\ncountry %s: DFS-JP\n\nphy#0\ncountry 99: DFS-UNSET\n' "\$(cat "$W/land")" ;;
	*"scan dump") printf 'BSS aa(on wlp1s0)\n\tSSID: Neighbour\nBSS bb(on wlp1s0)\n\tSSID: Home\n' ;;
	*scan) [ ! -e "$W/wrong/busy" ] && echo "looks around" >> "$W/done" ;;
	*link) cat "$W/link" ;;
	esac
END
cat > "$W/bin/btmgmt" <<-END
	#!/bin/sh
	case "\$*" in
	info) echo "Index list with \$(grep -c ready "$W/hci") items"; ! grep -q ready "$W/hci" || printf 'hci0:\tPrimary controller\n' ;;
	config) ! grep -q bare "$W/hci" || printf 'hci0:\tUnconfigured controller\n' ;;
	"--index 0 public-addr "*)
		[ ! -e "$W/wrong/address" ] && grep -q 'bare\|down' "$W/hci" || exit 1
		echo "address" >> "$W/done"
		echo "\$4" > "$W/address"
		[ -e "$W/wrong/lost" ] && echo lost > "$W/hci" || echo ready > "$W/hci" ;;
	esac
END
cat > "$W/bin/python3" <<-END	# only for HCIDEVDOWN
	#!/bin/sh
	echo "\$*" | grep -q '0x400448ca, 0)' || exit 9
	echo down >> "$W/done"
	echo down > "$W/hci"
END
cat > "$W/bin/bluetoothctl" <<-END
	#!/bin/sh
	case "\$*" in
	show) printf 'Controller 02:00\n\tName: phone\n\tPowered: yes\n\tDiscoverable: no\n' ;;
	"devices Paired") printf 'Device aa Speaker\nDevice bb Keyboard\n' ;;
	"devices Connected") printf 'Device bb Keyboard\n' ;;
	esac
END
printf '#!/bin/sh\ncat "%s/log"\n' "$W" > "$W/bin/dmesg"
for f in speed memory storage rest battery clock graphics; do printf '#!/bin/sh\necho "%s %s" >> "%s/done"\n' $f '$1' "$W" > "$W/bin/f62-$f"; done
chmod +x "$W"/bin/*

boot() {	# boot [what is wrong]...: a new start of the phone; what is on its storage stays
	rm -rf "${W:?}/sys" "${W:?}/run" "${W:?}/wrong"
	rm -f "${W:?}/link" "${W:?}/land"
	mkdir -p "$W"/{etc/ztos,sys/module,firmware/brcm,run/zboot.wifi,run/zboot.bluetooth,wrong,sys/bus/pci/drivers/brcmfmac}
	touch "$W"/run/zboot.wifi/{pcie-exynos9820,cfg80211,brcmutil,brcmfmac,brcmfmac-wcc}.ko
	touch "$W"/run/zboot.bluetooth/{exynos-usi,samsung_tty,bluetooth,rfcomm,bnep,btbcm,hci_uart}.ko
	for f in semco_sem semco murata; do echo $f > "$W/firmware/brcm/bcm4375B1_$f.hcd"; done
	: > "$W/done"
	echo nothing > "$W/hci"
	for f in "$@"; do touch "$W/wrong/$f"; done
}
run() {	# run wifi|bluetooth [verb]: its exit code in $rc
	rc=0
	: > "$W/log"
	PATH="$W/bin:$PATH" sh "$W/f62-$1" ${2:-} > "$W/out" 2>&1 || rc=$?
}
did() { [ "$(tr '\n' ';' < "$W/done")" = "$1" ]; }
says() { grep -q "$1" "$W/log"; }
asks() { printf '# on\n%s\n' "$2" > "$W/etc/ztos/f62-$1"; }
zone() { ln -sfn "/usr/share/zoneinfo/$1" "$W/etc/localtime"; }
echo 33-51 > "$W/module"
echo bare > "$W/begins"
mkdir -p "$W/etc"
echo 0123456789abcdef0123456789abcdef > "$W/etc/machine-id"
zone Asia/Kolkata
K=${W:?}/var/lib/zboot

echo "-- Wi-Fi"
early="speed good;memory good;storage good;rest good;battery good;clock good;graphics good;"
drivers="udev control --reload;cfg80211.ko;brcmutil.ko;brcmfmac.ko feature_disable=0x10;brcmfmac-wcc.ko;pcie-exynos9820.ko dry=0;"
usual="$early${drivers}udev settle -t 10;country IN;"
boot; run wifi start; [ $rc = 0 ] && did "" && says "no $W/etc/ztos/f62-wifi" && [ ! -e "$K/wifi" ] || die "without a file that allows it"
asks wifi off; run wifi start; [ $rc = 0 ] && did "" && says ': off, as' && [ ! -e "$K/wifi" ] || die "off"
for line in "" "yes" "On" "IN on"; do
	asks wifi "$line"; run wifi start; [ $rc = 1 ] && did "" && says 'neither on nor dry nor off' && [ ! -e "$K/wifi" ] || die "for '$line': $rc"
done
cp "$PORT"/ztos/samsung-f62/overlay/etc/ztos/f62-{wifi,bluetooth} "$W/etc/ztos/"
rm -r "${W:?}/run/zboot.wifi"; run wifi start; [ $rc = 0 ] && did "" && says 'has no drivers' && [ ! -e "$K/wifi" ] || die "a boot image without the drivers"
ok "nothing is loaded without /etc/ztos/f62-wifi, when it says off or nonsense, nor with a boot image that has no drivers"
boot; run wifi start; [ $rc = 0 ] && did "$usual" && says ': on: wlp1s0, module 33-51, by the rules of IN$' && [ "$(cat "$K/wifi") $(cat "$K/module")" = "trying 1 33-51" ] || die "a usual start"
run wifi good; [ $rc = 0 ] && [ ! -e "$K/wifi" ] && [ -e "$K/module" ] || die "good left a note"
ok "with the image's own all drivers are there before the chip is, and the early ones are no longer in doubt"
a=$(cat "$W/sys/class/net/wlp1s0/address")
[[ $a =~ ^02:[0-9a-f]{2}:[0-9a-f]{2}:[0-7][0-9a-f]:[0-9a-f]{2}:[0-9a-f]{2}$ ]] && grep -q '^MACAddress=00:90:4c:30:50:01 00:90:4c:12:d0:01$' "$W/run/systemd/network/10-f62-wifi.link" || die "its address: $a"
boot; run wifi start; [ "$(cat "$W/sys/class/net/wlp1s0/address")" = "$a" ] || die "another address at the next start"; run wifi good
echo 0123456789abcdef0123456789abcdee > "$W/etc/machine-id"; boot; run wifi start
[ "$(cat "$W/sys/class/net/wlp1s0/address")" != "$a" ] || die "the same address on another phone"; run wifi good
echo 0123456789abcdef0123456789abcdef > "$W/etc/machine-id"
ok "its address is one of its own, the same at each start"
zone Asia/Calcutta; boot; run wifi start; did "$usual" || die "the old name of the time zone"; run wifi good
zone Etc/UTC; boot; run wifi start; [ $rc = 0 ] && did "${usual%country IN;}" && says 'rules of no country in particular' || die "a time zone without a country"; run wifi good
asks wifi "on DE"; boot; run wifi start; did "${usual%IN;}DE;" || die "a country that is asked for"; run wifi good
zone Asia/Kolkata
ok "the rules are those of the time zone's country, or of the one asked for"
asks wifi dry; boot; run wifi start
[ $rc = 0 ] && did "${early}pcie-exynos9820.ko dry=1;-pcie_exynos9820;" && says 'only looked: dry: 21 writes logged' && [ ! -e "$K/wifi" ] || die "dry"
ok "with \"dry\" the driver says what it would do, and is gone again"
asks wifi on
once="0000:01:00.0 > unbind;1 > remove;1 > relink;1 > rescan;"
boot driver; run wifi start; [ $rc = 0 ] && did "$early$drivers${once#*;}udev settle -t 10;country IN;" && says 'gave up: once more' && says ': on: ' || die "a driver that gives up at first"; run wifi good
boot firmware; run wifi start; [ $rc = 0 ] && did "$early$drivers${once}udev settle -t 10;country IN;" && says '30 s: once more' && says ': on: ' || die "a chip that does not start at first"; run wifi good
ok "a chip that does not start is switched off and on, once"
boot firmware again; run wifi start; [ $rc = 1 ] && did "$early$drivers${once}0000:01:00.0 > unbind;" && says 'off, because it did not start within 30 s' && [ ! -e "$K/wifi" ] || die "a chip that never starts"
rm "$K/module"
boot driver again; run wifi start; [ $rc = 1 ] && did "$early$drivers${once#*;}" && says 'off, because its driver gave up' && [ ! -e "$K/wifi" ] && [ "$(cat "$K/module")" = 33-51 ] || die "a driver that always gives up"
rm "$K/module"
boot link; run wifi start; [ $rc = 1 ] && did "$early${drivers}1 > relink;" && says 'off, because the chip does not answer' && [ ! -e "$K/wifi" ] && [ ! -e "$K/module" ] || die "no link"
run wifi; [ "$(cat "$W/out")" = "Wi-Fi is not on: nothing was loaded" ] || die "look, without a word in the log"
boot insmod-brcmfmac; run wifi start; [ $rc = 1 ] && did "${early}${drivers%brcmfmac-wcc*}" && says 'brcmfmac was not loaded' && [ ! -e "$K/wifi" ] || die "a driver that is not loaded"
PATH="$W/bin:$PATH" sh "$W/f62-wifi" > "$W/out"; [ "$(cat "$W/out")" = "Wi-Fi is not on: brcmfmac was not loaded" ] || die "look, without Wi-Fi"
ok "then it is let go of, the phone goes on without Wi-Fi, and the next start may try again"
boot; run wifi start; boot; run wifi start; [ $rc = 0 ] && did "" && says 'this one goes without' && [ "$(cat "$K/wifi")" = "failed 1" ] || die "after a crash"
rm "$K/wifi"
ok "after a start that did not last the next one goes without"
boot; run wifi start
echo "Not connected." > "$W/link"; run wifi; diff - "$W/out" <<-END || die "look, not connected"
	the chip is on, in a module 33-51, by the rules of IN
	not connected, 2 networks in reach
END
printf 'Connected to 11:22:33:44:55:66 (on wlp1s0)\n\tSSID: Home\n\tfreq: 5180.0\n\tRX: 1 bytes (2 packets)\n\tsignal: -52 dBm\n\trx bitrate: 6.0 MBit/s\n\ttx bitrate: 433.3 MBit/s VHT-MCS 9\n' > "$W/link"
run wifi; diff - "$W/out" <<-END || die "look, connected"
	the chip is on, in a module 33-51, by the rules of IN
	connected at 5180 MHz, -52 dBm, 433.3 MBit/s, 2 networks in reach
END
[ "$(grep -c "looks around" "$W/done")" = 1 ] || die "it looks around only when it is not connected"
echo "Not connected." > "$W/link"; touch "$W/wrong/busy"; run wifi; [ $rc = 0 ] && grep -q '^not connected, 2 networks' "$W/out" || die "look, while somebody else looks around"
echo 'brcmf_cfg80211_reg_notifier: Firmware rejected country setting' > "$W/refused"; PATH="$W/bin:$PATH" sh -c "cat '$W/refused' > '$W/log'; sh '$W/f62-wifi'" > "$W/out"
grep -q ', by its own rules, not the rules of IN$' "$W/out" || die "look, with a country the chip refused"
run wifi what; [ $rc = 2 ] && grep -q 'f62-wifi start' "$W/out" || die "an unknown word"; run wifi good
ok "without a word it says how good the connection is, and nobody's name or address"

echo "-- Bluetooth"
port="exynos-usi.ko;samsung_tty.ko;"
stack="bluetooth.ko;rfcomm.ko;bnep.ko;btbcm.ko;hci_uart.ko;"
usual="$early${port}on > control;${stack}address;"
F="$W/firmware/brcm/BCM4362A2.samsung,f62.hcd"
rm "$W/etc/ztos/f62-bluetooth"; boot; run bluetooth start; [ $rc = 0 ] && did "" && says "no $W/etc/ztos/f62-bluetooth" && [ ! -e "$K/bluetooth" ] || die "without a file that allows it"
asks bluetooth off; run bluetooth start; [ $rc = 0 ] && did "" && says ': off, as' && [ ! -e "$K/bluetooth" ] || die "off"
asks bluetooth yes; run bluetooth start; [ $rc = 1 ] && did "" && says 'neither on nor off' && [ ! -e "$K/bluetooth" ] || die "yes"
cp "$PORT/ztos/samsung-f62/overlay/etc/ztos/f62-bluetooth" "$W/etc/ztos/"
rm -r "${W:?}/run/zboot.bluetooth"; run bluetooth start; [ $rc = 0 ] && did "" && says 'has no drivers' && [ ! -e "$K/bluetooth" ] || die "a boot image without the drivers"
ok "nothing is loaded without /etc/ztos/f62-bluetooth, when it says off or nonsense, nor with a boot image that has no drivers"
rm -f "$K/module"; boot; run bluetooth start; [ $rc = 1 ] && did "" && says 'Wi-Fi has to be on once' && [ ! -e "$K/bluetooth" ] || die "without knowing the module"
echo 33-99 > "$K/module"; boot; run bluetooth start; [ $rc = 1 ] && did "" && says 'in (33-99)' && [ ! -e "$K/bluetooth" ] || die "a module nobody knows"
ok "nor when it is not known whose module the chip is in"
for m in 33-51:semco_sem 33-53:semco_sem 33-41:semco 22-43:murata; do
	echo "${m%:*}" > "$K/module"; boot; run bluetooth start; [ $rc = 0 ] && did "$usual" && [ "$(cat "$F")" = "${m#*:}" ] && says "on, with the firmware for module ${m%:*}" || die "module $m"
	[ "$(cat "$K/bluetooth")" = "trying 1" ] || die "no note"; run bluetooth good; [ ! -e "$K/bluetooth" ] || die "good left a note"
done
echo 33-51 > "$K/module"; boot; rm "$W/firmware/brcm/bcm4375B1_semco_sem.hcd"; run bluetooth start; [ $rc = 1 ] && did "" && says 'there is no ' && [ ! -e "$K/bluetooth" ] || die "without the firmware"
ok "each module gets its maker's firmware, and the port is kept awake before the chip is switched on"
b=$(cat "$W/address")
[[ $b =~ ^02:[0-9a-f]{2}:[0-9a-f]{2}:[0-7][0-9a-f]:[0-9a-f]{2}:[0-9a-f]{2}$ ]] && [ "$b" != "$a" ] || die "its address: $b"
echo ready > "$W/begins"; boot; run bluetooth start; [ $rc = 0 ] && did "${usual%address;}down;address;" && [ "$(cat "$W/address")" = "$b" ] || die "a chip that already has an address"; run bluetooth good
echo bare > "$W/begins"
ok "it gets an address of its own, not Wi-Fi's, and is taken down for that if need be"
asks bluetooth "on sleep"; boot; run bluetooth start; [ $rc = 0 ] && did "${usual/on > control;/}" || die "on sleep"; run bluetooth good
asks bluetooth on
ok "with \"on sleep\" the port may sleep"
ends() { [ $rc = 1 ] && did "$1" && says "$2" && [ ! -e "$K/bluetooth" ] || die "$3"; }
boot port; run bluetooth start; ends "$early$port" 'its serial port is not there' "no port"
boot silent; run bluetooth start; ends "${usual%address;}" 'the chip does not answer' "a chip that does not answer"
boot address; run bluetooth start; ends "${usual%address;}" 'does not take an address' "a chip that does not take the address"
boot lost; run bluetooth start; ends "$usual" 'did not come back with its address' "a chip that is gone after that"
PATH="$W/bin:$PATH" sh "$W/f62-bluetooth" > "$W/out"; [ "$(cat "$W/out")" = "Bluetooth is not on: off, because the chip did not come back with its address" ] || die "look, without Bluetooth"
boot insmod-btbcm; run bluetooth start; ends "${usual%hci_uart*}" 'btbcm was not loaded' "a driver that is not loaded"
ok "a chip that does not answer, does not take the address or does not come back with it: the phone goes on without"
boot; run bluetooth start; boot; run bluetooth start; [ $rc = 0 ] && did "" && says 'this one goes without' && [ "$(cat "$K/bluetooth")" = "failed 1" ] || die "after a crash"
rm "$K/bluetooth"
ok "after a start that did not last the next one goes without"
boot; run bluetooth start; run bluetooth; diff - "$W/out" <<-END || die "look"
	the chip is on. Bluetooth is switched on
	2 devices are paired, 1 connected
END
run bluetooth what; [ $rc = 2 ] && grep -q 'f62-bluetooth start' "$W/out" || die "an unknown word"
ok "without a word it says whether it is on, and nobody's name or address"
echo "RADIO_OK ($n checks)"
