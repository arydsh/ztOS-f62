# How warm does the phone get, and how fast does it stay, when its cores work as hard as they
# can? On the phone itself, as root, with the heat guard in charge as always; five minutes, or
# with a number of seconds for the last part (240) less:
#
#   scripts\ztos-on-phone.ps1 -Script f62-port\tests\on-phone-heat.sh
#
# It needs speed-probe (tests/speed-probe.c) in /run/trial, which reads the sensors every 2 ms
# and would end the work itself at 88 C. The screen is switched on, and ztOS's power manager
# rests from then on: with the screen off it lowers the speeds and leaves programs two cores.
#
# With the clocks the bootloader leaves, four minutes took the phone to 75 C, where the tasks
# had to leave the fast cores again and again, and did 7600 rounds of the work a second.
export LC_ALL=C
seconds=${1:-240}
probe=/run/trial/speed-probe
P=/sys/module/f62_cpufreq/parameters
[ -x $probe ] || { echo "no $probe"; exit 1; }
trap 'pkill -x speed-probe; systemctl kill -s CONT zrnperfd' EXIT
python3 - <<'PY'
import glob, os, struct, time
name = lambda e: open(f"/sys/class/input/{e}/device/name").read().strip()
if "Off" in open(glob.glob("/sys/class/drm/card*-*/dpms")[0]).read():
    keys = os.open("/dev/input/" + next(e for e in os.listdir("/sys/class/input") if e.startswith("event") and name(e) == "gpio-keys"), os.O_WRONLY)
    for pressed in (1, 0):
        os.write(keys, struct.pack("llHHi", 0, 0, 1, 116, pressed) + struct.pack("llHHi", 0, 0, 0, 0, 0))
        time.sleep(0.08)
    time.sleep(3)
PY
systemctl kill -s STOP zrnperfd
for part in system.slice user.slice init.scope machine.slice; do
	[ ! -e /sys/fs/cgroup/$part/cpuset.cpus ] || echo 0-7 > /sys/fs/cgroup/$part/cpuset.cpus
done
sum=$($probe sum) bad=
guard() { sed 's/.*state=\([^ ]*\) .*allowed=\(.*\)/\1, may run at \2 MHz/;s/.*state=\([^ ]*\) highest.*/\1/' /run/zguard/state; }
# several of the probe's answers together; it says -1 for a core that it was not allowed to use
rounds() { cat "$@" | awk '$1 != "heat" { n += $2; if ($3 > 0) bad = 1; if ($3 < 0) kept = 1 } END { printf "%.0f rounds a second%s%s", n, bad ? ", WRONG RESULTS" : "", kept ? ", NOT ON ALL CORES" : "" }'; }
heat() { cat "$@" | awk '$1 == "heat" { if (!from || $2 < from) from = $2; if ($3 > most) most = $3; if ($4) stopped = 1 } END { printf "%d to %d C%s", from, most, stopped ? ", STOPPED" : "" }'; }
for try in "all eight cores=01234567" "both middle cores=45" "both big cores=67"; do
	sleep 5
	$probe work ${try#*=} 3000 $sum 88 /run/trial/guard-${try#*=}.txt > /run/trial/work.txt || bad=1
	echo "three seconds of ${try%=*}: $(heat /run/trial/work.txt), $(rounds /run/trial/work.txt)"
	! grep -q "^heat.* [1-9][0-9]*$" /run/trial/work.txt || bad=1
done
sleep 5
rm -f /run/trial/crowd-*.txt
for i in $(seq 32); do $probe work 01234567 6000 $sum 88 > /run/trial/crowd-$i.txt & done
wait
echo "six seconds of 256 busy programs: $(heat /run/trial/crowd-*.txt), $(rounds /run/trial/crowd-*.txt)"
heat /run/trial/crowd-*.txt | grep -q STOPPED && bad=1
rounds /run/trial/crowd-*.txt | grep -q "[A-Z]" && bad=1
sleep 5; most=0
for i in $(seq 15); do
	$probe work 01234567 400 $sum 88 > /run/trial/work.txt || bad=1
	set -- $(tail -n 1 /run/trial/work.txt); [ $3 -le $most ] || most=$3; [ $4 = 0 ] || bad=1
	sleep 1.1
done
echo "fifteen times 0.4 s of all eight cores: at most $most C, the last time $(rounds /run/trial/work.txt)"
sleep 10
echo "$seconds seconds of all eight cores:"
before=$(cut -d' ' -f14,15 /proc/$(pidof zguard)/stat)
$probe work 01234567 $((seconds * 1000)) $sum 88 > /run/trial/work.txt &
work=$!
for i in $(seq 0 $((seconds / 10 - 1))); do
	echo "$((i * 10)) s: $(sed 's/temperature=\([0-9]*\).*/\1/' /run/zguard/state) C, $(guard), runs at $([ -e $P/now_khz ] && sed 's/000\>//g;s/2400666/2400/' $P/now_khz || echo "the bootloader's speeds")"
	sleep 10
done
wait $work || bad=1
echo "$(heat /run/trial/work.txt), $(rounds /run/trial/work.txt)"
echo "the guard itself needed $(echo "$before $(cut -d' ' -f14,15 /proc/$(pidof zguard)/stat)" | awk -v s=$seconds '{ printf "%.1f", ($3 + $4 - $1 - $2) / s }') % of one core"
! grep -q "^heat.* [1-9][0-9]*$" /run/trial/work.txt || bad=1
[ -z "$bad" ] && grep -q state=normal /run/zguard/state && echo HEAT_OK || { echo "HEAT_FAILED: $(cat /run/zguard/state)"; exit 1; }
