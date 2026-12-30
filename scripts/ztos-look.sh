# Is ztOS all right on the phone? Run there as root, by ztos-on-phone.ps1.
#
# It reads, except for one file of 512 MB of noise in ztOS's own file system, which is
# compared after a trip to the storage and back, and removed again. No other partition is
# touched, not even to see whether that would be refused.
export LC_ALL=C
bad=0
ok() { echo "ok     $*"; }
fail() { echo "FAIL   $*"; bad=$((bad + 1)); }
is() { [ "$2" = "$3" ] && ok "$1: $2" || fail "$1: $2, expected $3"; }
B=/sys/class/block

state=$(timeout 120 systemctl is-system-running --wait)
is "system" "$state" running
[ "$state" = running ] || systemctl --failed --no-legend --plain | sed 's/^/       /'
ok "$(uname -r), $(cut -d. -f1 /proc/uptime) s after the start, $(cat /proc/loadavg | cut -d' ' -f1-3) busy"
is "cores" "$(cat /sys/devices/system/cpu/online)" 0-7
mem=$(awk '/MemTotal/ {print int($2 / 1024)}' /proc/meminfo)
[ "$mem" -gt 7000 ] && ok "memory: $mem MB, $(awk '/MemAvailable/ {print int($2 / 1024)}' /proc/meminfo) free" || fail "memory: only $mem MB"

root=$(findmnt -no SOURCE /)
part=${root#/dev/}
disk=${part%%[0-9]*}
is "file system" "$(findmnt -no FSTYPE /) $(findmnt -no OPTIONS / | cut -d, -f1)" "ext4 rw"
grep -qx PARTNAME=userdata "$B/$part/uevent" && ok "it is on userdata, $(df --output=size -BG / | tail -n 1 | tr -d ' ') with $(df --output=avail -BG / | tail -n 1 | tr -d ' ') free" || fail "it is on $root"
is "may be written" "$(grep -l 0 $B/sd*/ro | cut -d/ -f5 | sort | tr '\n' ' ')" "$disk $part "
unit=$(readlink -f "$B/$disk/device")
is "the kernel's window" "$(cat /sys/module/ufshcd_core/parameters/write_window)" "${unit##*:} $(($(cat "$B/$part/start") / 8)) $(($(cat "$B/$part/size") / 8))"

[ "$(systemctl is-active zboot-guards)" = active ] && grep -q state=normal /run/zguard/state && ok "heat guard and watchdog: $(cat /run/zguard/state)" || fail "guard: $(systemctl is-active zboot-guards), $(cat /run/zguard/state)"
[ -e /run/zboot.hold ] && ok "the ten-minute restart is called off" || fail "the phone will restart ten minutes after its start"
# With /etc/ztos/f62-speed the processor's speed follows the load and the temperature
if [ -e /etc/ztos/f62-speed ]; then
	P=/sys/module/f62_cpufreq/parameters
	is "speed control" "$(systemctl is-active f62-speed) $(ls /sys/devices/system/cpu/cpufreq | grep policy | tr '\n' ' ')$(cat $P/send $P/stopped | tr '\n' ' ')" "active policy0 policy4 policy6 Y N "
	f62-speed | sed 's/^/       /'
else
	ok "the processor stays at the bootloader's speeds"
fi
# With /etc/ztos/f62-battery it is known how full the battery is; the driver comes with the start image
if [ -e /etc/ztos/f62-battery ] && [ -e /run/zboot.battery ]; then
	is "battery" "$(systemctl is-active f62-battery) $(cat /sys/class/power_supply/max170xx_battery/present) $(sed -n 's/^failures=//p' /sys/module/f62_battery/parameters/now)" "active 1 0"
	f62-battery | sed 's/^/       /'
else
	ok "the battery is left to the bootloader's settings"
fi
# With /etc/ztos/f62-graphics the graphics chip draws, into pictures that take turns on the screen
how=$(grep -sv '^#' /etc/ztos/f62-graphics | tail -n 1 | cut -d' ' -f1)
[ -e /run/zboot.graphics ] || how=
case $how in
on | screen)
	is "graphics" "$(systemctl is-active f62-graphics) $(ls /dev/dri | grep -c renderD) $(ls /sys/bus/platform/drivers/f62-display | grep -c display)" "active $([ $how = on ] && echo 1 || echo 0) 1"
	f62-graphics | sed 's/^/       /' ;;
*) ok "the processor draws, into the bootloader's picture" ;;
esac
is "touchscreen" "$(cat /sys/bus/i2c/devices/1-0048/input/input*/name)" s6sy761
log=$(ls /home/*/.local/state/ztmetro.log | head -n 1)
drawn() { pgrep -x ztmetro > /dev/null && grep -q "splash removed" "$log"; }	# without it the log is that of an earlier start
for i in $(seq 60); do drawn && break; sleep 1; done
drawn && ok "ztMETRO has drawn its first screen" || fail "ztMETRO: $(tail -n 2 "$log")"
by=$(sed -n 's/.*renderer: \(.*\), OpenGL.*/\1/p' "$log" | tail -n 1)
case $how-$by in on-Mali-G76* | screen-llvmpipe* | off-llvmpipe* | -llvmpipe*) ok "it draws with $by" ;; *) fail "it draws with ${by:-nothing}" ;; esac
# Where programs may run is up to ztOS's power manager. Its interface gets the four small cores if the
# graphics chip draws, else all of them, and two while the screen is off
[ "$how" = on ] && all=0-3 || all=0-7
may=$(sed -n 's/^Cpus_allowed_list:[[:space:]]*//p' "/proc/$(pgrep -ox ztmetro)/status")
screen=$(sed -n 's/^screen=//p' /run/zrnperfd.status)
case "$(systemctl is-active zrnperfd) $screen $may" in
"active on $all" | "active off $all" | "active off 0-1") ok "ztMETRO may use the cores $may, the screen is $screen" ;;
*) fail "ztMETRO may use the cores $may, the screen is $screen, zrnperfd is $(systemctl is-active zrnperfd)" ;;
esac
# Wi-Fi and Bluetooth, the two halves of the radio chip. What they say has nobody's name or address in it
for half in wifi bluetooth; do
	asked=$(grep -sv '^#' /etc/ztos/f62-$half | tail -n 1 | cut -d' ' -f1)
	if [ "$asked" = on ] && [ -e /run/zboot.$half ]; then
		said=$(f62-$half | paste -sd ' ')
		case "$(systemctl is-active f62-$half) $said" in "active the chip is on"*) ok "$half: $said" ;; *) fail "$half: $said" ;; esac
	else
		ok "$half is not used"
	fi
done
[ -n "$(swapon --noheadings)" ] && ok "swap: $(swapon --noheadings --show=NAME,SIZE | tr -s ' ' | tr '\n' ' ')" || ok "no swap"

# noise to the storage and back
f=/var/tmp/ztos-look.noise
head -c 512M /dev/urandom > /dev/shm/noise
sum=$(sha256sum < /dev/shm/noise)
t0=$(date +%s%N)
dd if=/dev/shm/noise of=$f bs=4M conv=fsync 2>/dev/null
t1=$(date +%s%N)
echo 3 > /proc/sys/vm/drop_caches
back=$(dd if=$f bs=4M iflag=direct 2>/dev/null | sha256sum)
t2=$(date +%s%N)
rm -f $f /dev/shm/noise
sync
[ "$sum" = "$back" ] && ok "512 MB written and read back right: $((512 * 1000000000 / (t1 - t0))) and $((512 * 1000000000 / (t2 - t1))) MB/s" || fail "512 MB came back different"
ok "sensors: $(/usr/local/lib/zboot/zguard look | sed 's/.*; hottest/hottest/')"

wrong='Unable to handle|Internal error|BUG:|WARNING:|Oops|Bad page|SError|rcu.*stall|soft lockup|hard LOCKUP|EXT4-fs error|I/O error|ufshcd.*(error handl|abort|timeout|fatal)|refused SCSI|f62-cpufreq.*(asked for|too many|no word)|f62_battery.*does not (take|answer)|panfrost.*(sched timeout|fault|powering up)|f62-display.*(did not|could not)|brcmfmac.*(timed out|halted|crash)|hci0.*(timeout|hardware error)'
n=$(dmesg | grep -cE "$wrong")
[ "$n" = 0 ] && ok "no fault in the kernel's log" || { fail "$n lines of faults in the kernel's log, the first:"; dmesg | grep -E "$wrong" | head -n 8 | cut -c1-180 | sed 's/^/       /'; }
n=$(journalctl -b -p 3 --no-pager -q | grep -c .)
[ "$n" = 0 ] && ok "no error in the journal" || { echo "       $n errors in the journal, the last:"; journalctl -b -p 3 --no-pager -q -o cat | sort | uniq -c | sort -rn | head -n 8 | cut -c1-180 | sed 's/^/       /'; }
[ $bad = 0 ] && echo ZTOS_ON_PHONE_OK || { echo "ZTOS_ON_PHONE_FAILED ($bad)"; exit 1; }
