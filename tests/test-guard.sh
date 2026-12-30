#!/bin/bash
# Test f62-port/ztos/zguard.c, the watchdog and heat guard, without a phone: its
# registers are a file, its seconds are short, and its tasks are ones made here.
#
#   test-guard.sh        (in WSL)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
S10=${S10:-$HOME/ztos-f62/src/ztOS-beyond1lte}
W=$(mktemp -d); G=
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$W"' EXIT
n=0
ok() { n=$((n + 1)); echo "  ok: $*"; }
die() { echo "FAILED: $*" >&2; cat "$W/kmsg" >&2 || true; exit 1; }

FLAGS=(-O2 -Wall -Wextra -Werror)
fake=(-DMEM="\"$W/mem\"" -DKMSG="\"$W/kmsg\"" -DPROC="\"$W/proc\"" -DFREEZE="\"$W/freeze\""
	-DSYSRQ="\"$W/sysrq\"" -DNOPET="\"$W/nopet\"" -DSTATE="\"$W/state\"" -DDRIVER="\"$W/driver\"" -DMOST="\"$W/most\"")
gcc "${FLAGS[@]}" "${fake[@]}" -DSECOND=40000000L -o "$W/zguard" "$PORT/ztos/zguard.c"
gcc "${FLAGS[@]}" "${fake[@]}" -DSECOND=400000000L -o "$W/zguard-slow" "$PORT/ztos/zguard.c"

poke() { python3 -I -c 'import sys,struct
f=open(sys.argv[1],"r+b")
for a in sys.argv[2:]:
    k,v=a.split("="); f.seek(int(k,0)); f.write(struct.pack("<I",int(v,0)))' "$W/mem" "$@"; }
peek() { python3 -I -c 'import sys,struct
f=open(sys.argv[1],"rb"); f.seek(int(sys.argv[2],0)); print(struct.unpack("<I",f.read(4))[0])' "$W/mem" "$1"; }
heat() {	# heat <C>: the third big core there, the rest at 40; calibrated 100 -> 25 C, 160 -> 85 C
	local a=() s cold=$((100 + 40 - 25)) hot=$((100 + $1 - 25))
	a=($((0x10090084 + 4 * 4))=$((cold << 16 | hot)))	# sensor 8, low half; in one step, the guard may look at any time
	for s in 0 1 2 3 5; do a+=($((0x10090084 + 4 * s))=$((cold << 16 | cold))); done
	for s in 0 1 2 3 4; do a+=($((0x100a0084 + 4 * s))=$((cold << 16 | cold))); done
	poke "${a[@]}"
}
fresh() {	# a new set of registers, as uniLoader and S-Boot leave them
	rm -rf "$W"/{mem,kmsg,sysrq,nopet,state,freeze,driver,most,saved}
	truncate -s $((0x100b0000)) "$W/mem"
	: > "$W/kmsg"; : > "$W/sysrq"; echo -n 0 > "$W/freeze"
	local a=() s
	for s in 0 1 2 3 4 5 6 7 8 9 10; do
		a+=($((0x10090000 + 4 * s))=$((1 << 23 | 160 << 9 | 100)) $((0x100a0000 + 4 * s))=$((1 << 23 | 160 << 9 | 100)))
	done
	poke 0x10050000=0xff39 0x10050004=0x5cfd 0x10050008=0x563b 0x10022048=0x200000 0x1002204c=0x200000 "${a[@]}"
	heat 40
}
start() { LD_PRELOAD=${1:-$W/saves.so} "$W/zguard" & G=$!; sleep 0.3; }
stop() { kill "$G"; wait "$G" || true; }
until_said() { for _ in $(seq 60); do grep -q -- "$1" "$W/kmsg" && return 0; sleep 0.05; done; die "it never said: $1"; }
cores() { taskset -p "$T" | sed 's/.*: //'; }

# A sync() that only says that it was asked for, and one that takes longer than the test looks,
# for storage that does not answer. The real one would wait for all of WSL: next to the other
# tests, right after a build, that was more than ten seconds.
printf '#include <fcntl.h>\n#include <unistd.h>\nvoid sync(void) { close(open("%s", O_CREAT | O_WRONLY, 0600)); }\n' "$W/saved" |
	gcc -shared -fPIC -x c -o "$W/saves.so" -
printf '#include <unistd.h>\nvoid sync(void) { sleep(20); }\n' | gcc -shared -fPIC -x c -o "$W/stuck.so" -

# a task to move about, and nobody else's
sleep 1000 & T=$!
mkdir -p "$W/proc/$T/task/$T" "$W/proc/self" "$W/proc/irq"

echo "== the same temperatures as the S10's script"
gcc "${FLAGS[@]}" -x c -o "$W/devmem" - <<'C'
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(int c, char **v)
{
	uint32_t x;
	int f = open(getenv("FAKE_MEM"), O_RDONLY);
	if (c < 2 || pread(f, &x, 4, strtoul(v[1], 0, 0)) != 4) return 1;
	printf("0x%08X\n", x);
	return 0;
}
C
sed '/^state=normal$/,$d' "$S10/kernel/beyond1lte/zthermal.sh" > "$W/zthermal"
grep -q '^hottest() {' "$W/zthermal" || die "zthermal.sh has changed"
{ echo hottest; echo 'echo $HOTTEST'; } >> "$W/zthermal"
for i in $(seq 40); do
	fresh
	python3 -I - "$W/mem" "$i" <<'P'
import random, struct, sys
r = random.Random(int(sys.argv[2])); f = open(sys.argv[1], "r+b")
def put(a, v): f.seek(a); f.write(struct.pack("<I", v))
for base in (0x10090000, 0x100a0000):
    two = r.random() < .8
    trims = [(a, a + r.randint(45, 70)) for a in (r.randint(60, 110) for _ in range(16))]
    for s, (a, b) in enumerate(trims): put(base + 4 * s, two << 23 | b << 9 | a)
    for k in range(8):
        lo, hi = (min(511, max(0, trims[(2 * k + j) % 16][0] + r.randint(-20, 70))) for j in (0, 1))
        put(base + 0x84 + 4 * k, hi << 16 | lo)
if r.random() < .3: put(0x10022048, 0x300000)	# the second block left out
P
	want=$(FAKE_MEM=$W/mem PATH=$W:$PATH sh "$W/zthermal" 2>/dev/null)
	got=$("$W/zguard" look | sed 's/.*hottest \(-*[0-9]*\) C$/\1/')
	[ "$want" = "$got" ] || die "set $i: the script says $want C, zguard $got C"
done
ok "40 made-up sets of sensors, the same hottest temperature each time"

echo "== the watchdog"
fresh; start
[ "$(peek 0x10050008)" -eq $((0x5cfd)) ] || die "not reloaded with 30 s"
poke 0x10050008=5; sleep 0.4
[ "$(peek 0x10050008)" -eq $((0x5cfd)) ] || die "not reloaded again"
ok "reloaded, again and again"
stop
[ "$(peek 0x10050008)" -eq $((0xffff)) ] || die "told to stop, it left $(peek 0x10050008)"
ok "told to stop, it leaves the longest time"
fresh; start; touch "$W/nopet"; until_said 'no more reloads'; poke 0x10050008=5; sleep 0.5
[ "$(peek 0x10050008)" -eq 5 ] || die "still reloaded after nopet"
stop; [ "$(peek 0x10050008)" -eq 5 ] || die "reloaded at the end in spite of nopet"
ok "nopet ends it for good"
fresh; poke 0x10050000=0xff18; start; poke 0x10050008=7; sleep 0.4
[ "$(peek 0x10050008)" -eq 7 ] || die "it touched a watchdog that is not uniLoader's"
stop; [ "$(peek 0x10050008)" -eq 7 ] || die "it touched a watchdog that is not uniLoader's at the end"
ok "a watchdog that is not uniLoader's is left alone"
fresh; "$W/zguard" restart-in 10
[ "$(peek 0x10050008)" -eq $((0x5cfd * 10 / 30)) ] || die "restart-in 10 gave $(peek 0x10050008)"
"$W/zguard" restart-in 80; [ "$(peek 0x10050008)" -eq $((0x5cfd * 80 / 30)) ] || die "restart-in 80 gave $(peek 0x10050008)"
for bad in 0 81 -3 x; do ! "$W/zguard" restart-in $bad 2>/dev/null || die "restart-in $bad was accepted"; done
! "$W/zguard" what 2>/dev/null || die "an unknown word was accepted"
poke 0x10050000=0; ! "$W/zguard" restart-in 10 || die "restart-in with no watchdog running"
ok "restart-in sets the time asked for, and refuses nonsense"

echo "== heat"
fresh; start; [ "$(cores)" = "$(taskset -p $$ | sed 's/.*: //')" ] || die "tasks moved at 40 C"
[ "$(cat "$W/state/temp")" = 40 ] || die "it reports $(cat "$W/state/temp") C, not 40"
heat 74; sleep 0.3; ! grep -q 'small cores' "$W/kmsg" || die "acted at 74 C"
heat 75; until_said '75 C: tasks are kept on the small cores'; [ "$(cores)" = f ] || die "cores $(cores) at 75 C"
taskset -p ff "$T" > /dev/null; sleep 0.8; [ "$(cores)" = f ] || die "a task that moved back stayed there"
heat 61; sleep 0.3; [ "$(cores)" = f ] || die "over already at 61 C"
[ "$(cat "$W/freeze")" = 0 ] || die "paused below 85 C"
heat 59; until_said '59 C: all cores again'; [ "$(cores)" = ff ] || die "cores $(cores) at 59 C"
ok "75 C: small cores until it is below 60 C"
heat 85; until_said '85 C: the session is paused'; [ "$(cat "$W/freeze")" = 1 ] || die "not paused at 85 C"
grep -q 'state=paused highest=85' "$W/state/state" || die "state: $(cat "$W/state/state")"
heat 70; sleep 0.3; [ "$(cat "$W/freeze")" = 1 ] || die "goes on at 70 C"
heat 55; until_said '55 C: all cores again'; [ "$(cat "$W/freeze")" = 0 ] || die "still paused at 55 C"
ok "85 C: the session is paused until it is below 60 C"
heat 90; until_said '90 C: the session is paused'; stop; [ "$(cat "$W/freeze")" = 0 ] || die "it left the session paused"
fresh; echo -n 1 > "$W/freeze"; start; [ "$(cat "$W/freeze")" = 0 ] || die "a pause of the guard before stayed"
ok "no pause outlives the guard"
stop; fresh; "$W/zguard-slow" & G=$!; sleep 0.3	# its second is 400 ms, and 100 C last 200 to 250
python3 -I -c 'import os,struct,sys,time
f=os.open(sys.argv[1],os.O_RDWR)
for v in 175,115: os.pwrite(f,struct.pack("<I",115<<16|v),0x10090094); time.sleep(.2)' "$W/mem"
sleep 0.6; grep -q '100 C: the session is paused' "$W/kmsg" || die "100 C for half a second were not seen"
! grep -q 'restarting now' "$W/kmsg" || die "100 C for half a second restarted the phone"
stop; fresh; start
heat 96; until_said '96 C: restarting now'
left=$(peek 0x10050008); [ "$left" -le $((0x5cfd * 3 / 30)) ] || die "at 96 C the watchdog has $left"
now=; for _ in $(seq 200); do [ "$(peek 0x10050008)" -ne 1 ] || now=1; [ ! -s "$W/sysrq" ] || break; sleep 0.05; done
[ "$(cat "$W/sysrq")" = b ] || die "no second way out at 96 C"
[ -e "$W/saved" ] || die "it did not save anything first"
[ -n "$now" ] || die "with everything saved the watchdog still had its 3 s"
kill -9 "$G"; wait "$G" 2>/dev/null || true
ok "95 C for a second: restart, half a second of 100 C: not"
fresh; start "$W/stuck.so"; heat 96; until_said '96 C: restarting now'; sleep 0.5
[ "$(peek 0x10050008)" -eq $((0x5cfd * 3 / 30)) ] || die "with the storage stuck the watchdog has $(peek 0x10050008)"
[ ! -s "$W/sysrq" ] || die "the storage was not stuck in this test"
kill -9 "$G"; wait "$G" 2>/dev/null || true
ok "the same within 3 s if the storage does not answer"
fresh; heat 90; start; until_said 'paused'
a=(); for s in $(seq 0 7); do a+=($((0x10090084 + 4 * s))=0 $((0x100a0084 + 4 * s))=0); done; poke "${a[@]}"
until_said 'no temperature can be read'; sleep 0.2
[ "$(cat "$W/freeze")" = 0 ] && [ "$(cores)" = f ] || die "blind: freeze $(cat "$W/freeze"), cores $(cores)"
heat 40; until_said '40 C: all cores again'; stop
ok "sensors that go silent: no pause, small cores, until they are back"
fresh; poke 0x1002204c=0x100000; start; until_said "sensors' clock is off"; [ "$(cores)" = f ] || die "cores $(cores) without sensors"
poke 0x10050008=5; sleep 0.4; [ "$(peek 0x10050008)" -eq $((0x5cfd)) ] || die "no reloads without sensors"
stop; ok "sensors without a clock are not read; the watchdog is still reloaded"

echo "== the processor's speed"
has_driver() { mkdir -p "$W/driver"; : > "$W/driver/limit_khz"; echo N > "$W/driver/stopped"; }
limit() { xargs < "$W/driver/limit_khz"; }
until_limit() { for _ in $(seq 60); do [ "$(limit)" = "$1" ] && return 0; sleep 0.05; done; die "$2: the limit is $(limit), not $1"; }
TOP="1950000 2400000 2080000" BOOT="1053000 1222000 1378000" LOW="442000 507000 520000"
fresh; has_driver; start
sleep 0.5; [ "$(limit)" = "$BOOT" ] || die "without a file that allows more: $(limit)"
grep -q 'allowed=1053/1222/1378$' "$W/state/state" || die "state: $(cat "$W/state/state")"
printf '# a line to skip\n\n1950 2400 2080\n' > "$W/most"; kill -HUP "$G"; until_limit "$TOP" "cool, and all allowed"
ok "S-Boot's speeds without /etc/ztos/f62-speed; told to read it, up to what it says"
heat 82; until_limit "$LOW" "82 C and it stays there"
heat 40; until_limit "$TOP" "cool again"
grep -q 'small cores' "$W/kmsg" && die "moved the tasks at 82 C, with speeds that obey"
heat 85; until_said '85 C: tasks are kept on the small cores'; [ "$(cat "$W/freeze")" = 0 ] || die "paused at 85 C with speeds that obey"
heat 90; until_said '90 C: the session is paused'
heat 40; until_said '40 C: all cores again'
ok "hot: down to the lowest; tasks move at 85 C and pause at 90 C"
echo Y > "$W/driver/stopped"; until_said 'can no longer be set'; sleep 0.2
grep -q 'allowed=stopped$' "$W/state/state" || die "state: $(cat "$W/state/state")"
: > "$W/kmsg"; heat 75; until_said '75 C: tasks are kept on the small cores'; heat 40; until_said '40 C: all cores again'
echo N > "$W/driver/stopped"; until_said 'follows the temperature'
rm -r "$W/driver"; sleep 0.3; heat 41; sleep 0.3; grep -q 'allowed=-$' "$W/state/state" || die "state: $(cat "$W/state/state")"
[ ! -e "$W/driver" ] || die "it made files where the driver was"
ok "a driver that gave up or is gone: 75 C and 85 C count again"
has_driver; until_limit "$TOP" "the driver is back"
a=(); for s in $(seq 0 7); do a+=($((0x10090084 + 4 * s))=0 $((0x100a0084 + 4 * s))=0); done; poke "${a[@]}"
until_said 'no temperature can be read'; until_limit "$BOOT" "blind"; stop
ok "no temperature: S-Boot's speeds"
for bad in "1950 2400" "1950 2400 2080 1" "1951 2400 2080" "1950 2400 2081" "1950 2401 2080" "1052 2400 2080" "a b c" "-1950 2400 2080" "1950000 2400000 2080000" ""; do
	fresh; has_driver; echo "$bad" > "$W/most"; start; sleep 0.3
	[ "$(limit)" = "$BOOT" ] || die "'$bad' allowed $(limit)"
	grep -q 'makes no sense' "$W/kmsg" || die "nothing said about '$bad'"
	stop
done
ok "ten kinds of nonsense in that file allow nothing"

# The same functions, on a phone that gets warm as the real one does. Its numbers come from
# tests/on-phone-speed.py, which wrote down every sensor every 2 ms while the cores worked:
# the model follows those curves to half a degree. Full load is what speed-probe does, and
# that is as hard as work gets.
cat > "$W/phone.c" <<'C'
#define main zguard_main
#include ZGUARD
#undef main
#include <math.h>
static const struct { int mhz; double mv; } levels[3][20] = {	/* the firmware's, and what the power chip then gave */
	{ {442,625}, {546,625}, {650,625}, {806,637.5}, {949,675}, {1053,700}, {1157,731.25}, {1300,775}, {1456,825}, {1586,868.75},
	  {1742,950}, {1846,1000}, {1950,1037.5} },
	{ {507,581.25}, {650,581.25}, {754,606.25}, {845,618.75}, {962,631.25}, {1066,650}, {1222,687.5}, {1404,718.75}, {1508,737.5}, {1586,750},
	  {1690,775}, {1794,812.5}, {1898,843.75}, {2002,875}, {2106,906.25}, {2210,956.25}, {2314,1006.25}, {2400,1056.25} },
	{ {520,581.25}, {624,587.5}, {728,600}, {819,612.5}, {936,625}, {1040,631.25}, {1144,662.5}, {1248,675}, {1378,687.5}, {1456,700},
	  {1560,718.75}, {1664,743.75}, {1820,787.5}, {1976,818.75}, {2080,856.25} }
};
/* C at the power of S-Boot's speeds: in the corner of the middle and in that of the big cores, by the group that
 * makes the heat, and by how long it takes to get there */
static const double heat[2][3][3] = {
	{ { 0, .21, 1.56 }, { 2.12, 1.99, 2.21 }, { 0, 0, 4.84 } },
	{ { .16, .34, 1.79 }, { 0, .08, 4.5 }, { 3.68, 3.85, 6.17 } }
}, takes[3] = { .01, .08, 2 };
/* and the whole phone, from four minutes of full load: C, s, and each group's share */
static const double later[2][2] = { { 3, 8 }, { 14, 200 } }, share[3] = { .14, .36, .5 };
static const double work[3] = { 4 * 406, 2 * 1614, 2 * 2655 };	/* rounds a second at S-Boot's speeds */

static double corner[2][3], whole[2];
static double speed(int g, int limit, double *power)
{
	const int boot = groups[g].boot;
	double at_boot = 0, mv = 0;
	int is = 0;

	for (int i = 0; i < 20 && levels[g][i].mhz; i++) {
		if (levels[g][i].mhz == boot)
			at_boot = levels[g][i].mv * levels[g][i].mv * boot;
		if (levels[g][i].mhz <= limit)
			is = levels[g][i].mhz, mv = levels[g][i].mv;
	}
	*power = mv * mv * is / at_boot;
	return (double)is / boot;
}
static double warm(double idle, const double power[3])	/* a millisecond of it */
{
	double most = 0, all = 0;

	for (int g = 0; g < 3; g++)
		all += share[g] * power[g];
	for (int i = 0; i < 2; i++)
		whole[i] += (later[i][0] * all - whole[i]) * .001 / later[i][1];
	for (int c = 0; c < 2; c++) {
		double t = idle + whole[0] + whole[1];
		for (int k = 0; k < 3; k++) {
			double goal = 0;
			for (int g = 0; g < 3; g++)
				goal += heat[c][g][k] * power[g];
			corner[c][k] += (goal - corner[c][k]) * (1 - exp(-.001 / takes[k]));
			t += corner[c][k];
		}
		most = fmax(most, t);
	}
	return most;
}
/* the sensors after so many ms at a fixed step, from an idle phone: as measured? */
static bool as_measured(int at, const char *cores, int ms, double from, double to)
{
	double power[3], t = 0;

	memset(corner, 0, sizeof(corner));
	memset(whole, 0, sizeof(whole));
	for (int i = 0; i < ms - 6; i++) {	/* the sensors are that late */
		for (int g = 0; g < 3; g++) {
			speed(g, mhz(g, at), &power[g]);
			power[g] *= cores[g] == 'x';
		}
		t = warm(from, power);
	}
	if (fabs(t - to) < 1.6)
		return true;
	printf("this is not the phone: step %d, cores %s, after %d ms it is %.1f C, not %.0f\n", at, cores, ms, t, to);
	return false;
}
static bool busy(const char *load, double t, int g)
{
	if (!strcmp(load, "full"))	/* a minute of rest every ten */
		return fmod(t, 600) < 540;
	if (!strcmp(load, "bursts"))
		return fmod(t, 2) < .4;
	return g == (!strcmp(load, "middle") ? 1 : 2);
}
int main(int argc, char **argv)	/* idle C, load, s, the most C, the least work */
{
	double idle = atof(argv[1]), seconds = atof(argv[3]), hot = 0, held = 0, did = 0, boot = 0, power[3];
	int asked[8], turns = 0, sensor = idle, look = 0;

	(void)argc;
	for (int g = 0; g < 3; g++)
		most[g] = groups[g].top;
	if (!as_measured(0, "xxx", 28, 51, 63) || !as_measured(0, "xxx", 38, 51, 65) || !as_measured(0, "-x-", 176, 50, 69) || !as_measured(0, "--x", 176, 51.5, 70) ||
	    !as_measured(BOOT_STEP, "xxx", 2400, 46.5, 63) || !as_measured(BOOT_STEP, "xxx", 30000, 47, 71) || !as_measured(BOOT_STEP, "xxx", 80000, 47, 74))
		return 2;
	memset(corner, 0, sizeof(corner));
	memset(whole, 0, sizeof(whole));
	for (int i = 0; i < 8; i++)
		asked[i] = BOOT_STEP;
	for (long ms = -10000; ms < seconds * 1000; ms++) {	/* ten quiet seconds first */
		for (int g = 0; g < 3; g++) {
			double load = ms >= 0 && busy(argv[2], ms / 1000., g) ? 1 : .03, f = speed(g, mhz(g, asked[(ms + 80000 + 2) % 8]), &power[g]);
			power[g] *= load;	/* a new limit takes some 6 ms */
			if (ms >= 0)
				did += load * f * work[g], boot += load * work[g];
		}
		double t = warm(idle, power);
		if ((ms + 80000) % 10 == 3)	/* the sensors' own pace */
			sensor = floor(t);
		if ((ms + 80000) % (1000 / PER_SECOND / LOOKS) == 7) {
			int next = next_step(step, sensor, look == 0);
			turns += ms >= 0 && next != step;
			step = next;
			look = (look + 1) % LOOKS;
		}
		asked[(ms + 80000) % 8] = step;
		hot = fmax(hot, t);
		if (fmod(ms / 1000., 600) >= 360 && t > held)	/* long work has made the whole phone warm by then */
			held = t;
	}
	printf("%s C when idle, %s: %.0f C at the most", argv[1], argv[2], hot);
	if (held)
		printf(", %.0f after minutes", held);
	printf(", %.2f times the work at S-Boot's speeds, %.1f changes a second\n", did / boot, turns / seconds);
	return hot >= atof(argv[4]) || did / boot < atof(argv[5]) || turns / seconds > 30;
}
C
gcc "${FLAGS[@]}" "${fake[@]}" -DSECOND=1000000000L -DZGUARD="\"$PORT/ztos/zguard.c\"" -o "$W/phone" "$W/phone.c" -lm
while read -r idle load seconds most least; do
	said=$("$W/phone" $idle $load $seconds $most $least) || die "a phone at $said"
	ok "a phone at $said"
done <<-'END'
	47 full 1800 77 .75
	35 full 1800 77 1
	58 full 1800 77 .5
	47 bursts 60 77 1.5
	58 bursts 60 77 1.1
	47 middle 10 77 1.6
	47 big 10 77 1.25
	58 middle 300 77 .9
END
# would it be noticed? With four looks a second a warm phone gets much warmer
gcc "${FLAGS[@]}" "${fake[@]}" -DLOOKS=1 -DSECOND=1000000000L -DZGUARD="\"$PORT/ztos/zguard.c\"" -o "$W/phone-slow" "$W/phone.c" -lm
said=$("$W/phone-slow" 58 bursts 60 77 0) && die "a guard that looks four times a second passes too: $said"
[[ "$said" == *"C at the most"* ]] || die "$said"
ok "four looks a second would not do: a phone at $said"

echo "== the phone's own build"
aarch64-linux-gnu-gcc "${FLAGS[@]}" -static -o "$W/zguard-arm" "$PORT/ztos/zguard.c"
file "$W/zguard-arm" | grep -q 'ARM aarch64.*statically linked' || die "not a static ARM program"
aarch64-linux-gnu-gcc "${FLAGS[@]}" -static "${fake[@]}" -DSECOND=40000000L -o "$W/zguard-arm-fake" "$PORT/ztos/zguard.c"
fresh; heat 53
[ "$(qemu-aarch64 "$W/zguard-arm-fake" look)" = "$("$W/zguard" look)" ] || die "the ARM build reads something else"
ok "static, and reads the same on ARM"
echo "GUARD_OK ($n checks)"
