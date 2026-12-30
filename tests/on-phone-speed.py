#!/usr/bin/env python3
"""The first time the Galaxy F62's processor speed is changed, on the phone itself, as root.

  on-phone-speed.py look     load the drivers so that they only act as if, and compare what
                             they found with the phone's registers. Nothing is sent.
  on-phone-speed.py try      then for real: each group of cores through every speed, one at a
                             time and slowly upwards, then all of them together in the heat
                             guard's steps
  on-phone-speed.py off      unload the drivers

It needs speed-probe next to it (speed-probe.c) and the drivers in /run/zboot.speed, and a
heat guard that does not control the speed yet: this script is the one that allows more than
S-Boot's. So it is for a system without /etc/ztos/f62-speed and with a guard from before that;
with today's it says so and changes nothing. "test-system.py trial" runs it in the emulated phone.

At every speed the power chip is asked whether the cores' supply has the voltage the
firmware's table gives for it, and then they do work whose result is known. The sensors are
read every 2 ms meanwhile, and at 70 C the work ends at once: two cores at 2.4 GHz make
their corner of the chip 20 C hotter within a fifth of a second. The curves for all the
cores stay in heat-*.txt. At the first thing that is not as it should be, or at 75 C, it
goes back to S-Boot's speeds and ends. If it dies, the driver does that by itself after
three seconds.
"""
import glob
import os
import re
import subprocess
import sys
import threading
import time
from pathlib import Path

here = Path(__file__).resolve().parent
PROBE = str(here / "speed-probe")
SUM = "3c8ae045119006db"	# speed-probe sum, on the PC
FROM, P = Path("/run/zboot.speed"), Path("/sys/module/f62_cpufreq/parameters")
C = "/sys/devices/system/cpu/cpufreq/policy"
# name: cpufreq's number, cores, S-Boot's speed, the lowest and the highest, in MHz
GROUPS = {"small": (0, "0123", 1053, 442, 1950), "middle": (4, "45", 1222, 507, 2400), "big": (6, "67", 1378, 520, 2080)}
BOOT = [g[2] for g in GROUPS.values()]
FAULTS = r"Unable to handle|Internal error|BUG:|WARNING:|Oops|SError|rcu.*stall|soft lockup|hard LOCKUP|f62-cpufreq.*(asked for|too many|error)"
EMULATED = "PROBE_PLACE" in os.environ	# a processor that always runs alike
REST_AT = 70	# C; there the work at one speed ends
STOP_AT = 75	# C; and here the whole trial: the heat guard begins to move the programs

limit = list(BOOT)	# MHz; the thread below repeats it twice a second
telling, ending = threading.Lock(), threading.Event()
warmest = [0]


def read(path):
    return Path(path).read_text().strip()


def renew():
    while not ending.wait(0.5):
        tell()


def tell():
    with telling:	# or the thread could write an older limit after a newer one
        try:
            (P / "limit_khz").write_text(" ".join(str(m * 1000) for m in limit))
        except OSError:
            pass


def heat():
    """the hottest of the chip's 17 sensors"""
    t = int(re.search(r"hottest (-?\d+) C", subprocess.run(["/usr/local/lib/zboot/zguard", "look"], capture_output=True, text=True).stdout)[1])
    not_too_warm(t)
    return t


def not_too_warm(t):
    warmest[0] = max(warmest[0], t)
    if t >= STOP_AT and sys.argv[1] == "try":
        stop(f"{t} C with the PLLs at {now()}")


def faults():
    return [l for l in subprocess.run(["dmesg"], capture_output=True, text=True).stdout.splitlines() if re.search(FAULTS, l)]


def back():
    limit[:] = BOOT
    ending.set()
    tell()


def stop(why):
    back()
    time.sleep(0.3)
    print(f"STOP: {why}\nback to S-Boot's speeds: {read(P / 'now_khz') if P.exists() else '-'}\nSPEED_TRIAL_FAILED")
    for line in faults()[-5:]:
        print("  " + line[:200])
    sys.exit(1)


def now():
    """what the PLLs run at, in MHz"""
    return [int(v) // 1000 for v in read(P / "now_khz").split()]


def same(a, b):
    return abs(a - b) <= b / 200


def volts():
    r = subprocess.run([PROBE, "volts"], capture_output=True, text=True)
    if r.returncode:
        stop(f"the power chip: {r.stderr.strip()}")
    return {n: int(v) / 1000 for n, v in (l.split() for l in r.stdout.splitlines())}


def table():
    """the firmware's voltages in mV: {name: {MHz: mV}}"""
    rows = [tuple(map(int, l.split())) for l in subprocess.run([PROBE, "table"], capture_output=True, text=True, check=True).stdout.splitlines()]
    return {name: {khz // 1000: uv / 1000 for d, khz, uv in rows if d == i + 2} for i, name in enumerate(GROUPS)}


def work(cores, ms, curve=None, rest_at=REST_AT):
    """rounds a second of each core, and in words how warm it got"""
    r = subprocess.run([PROBE, "work", cores, str(ms), SUM, str(rest_at)] + ([str(here / f"heat-{curve}.txt")] if curve else []), capture_output=True, text=True)
    rows = [l.split() for l in r.stdout.splitlines()]
    if r.returncode or len(rows) != len(cores) + 1:
        stop(f"cores {cores}: wrong results: {rows} {r.stderr.strip()}")
    before, top, after = map(int, rows.pop()[1:])
    not_too_warm(top)
    heat()
    if not all(float(r[1]) for r in rows):
        stop(f"it is too warm to work at all: {before} C")
    return [float(r[1]) for r in rows], f"{before} to {top} C" + (f" after {after} ms" if after else "")


def look():
    if P.exists():
        print("the drivers are loaded already")
    else:
        for m in ("exynos-mailbox", "acpm-protocol", "f62_cpufreq"):
            subprocess.run(["insmod", str(FROM / f"{m}.ko")], check=True)
            time.sleep(0.5)
    good = True

    def check(ok, what):
        nonlocal good
        good &= ok
        print(("ok     " if ok else "FAIL   ") + what)

    check(all(os.path.exists(C + str(g[0])) for g in GROUPS.values()), "three groups of cores: " + " ".join(sorted(os.path.basename(p) for p in glob.glob(C + "*"))))
    if not good:
        print("\n".join(faults()[-8:]))
        sys.exit("SPEED_LOOK_FAILED")
    for name, (n, cores, boot, low, top) in GROUPS.items():
        speeds = [int(v) // 1000 for v in read(f"{C}{n}/scaling_available_frequencies").split()]
        check(read(f"{C}{n}/related_cpus").replace(" ", "") == cores and speeds[0] == low and speeds[-1] == top and boot in speeds,
              f"{name}: cores {cores}, {len(speeds)} speeds from {speeds[0]} to {speeds[-1]} MHz")
    check(now() == BOOT, f"the PLLs are at S-Boot's speeds: {now()}")
    check(read(P / "send") + read(P / "stopped") == "NN" and [int(v) for v in read(P / "limit_khz").split()] == [b * 1000 for b in BOOT],
          "nothing is sent, and nothing above S-Boot's speeds would be allowed")
    check(not faults(), "no fault in the kernel's log")
    v = volts()
    check(all(450 <= x <= 2150 for x in v.values()), "the power chip answers: " + ", ".join(f"{n} {x:.0f} mV" for n, x in v.items()))
    print(f"{heat()} C\n" + ("SPEED_LOOK_OK" if good else "SPEED_LOOK_FAILED"))
    sys.exit(not good)


def go(i, mhz):
    """set one group's limit and wait until its PLL is there"""
    limit[i] = mhz
    tell()
    end = time.monotonic() + 1
    while not same(now()[i], mhz):
        if time.monotonic() > end:
            stop(f"asked for {mhz} MHz, the PLL is at {now()[i]}")
        time.sleep(0.02)
    if read(P / "stopped") != "N":
        stop("the driver gave up")


def power_manager(signal):
    """ztOS's own sets governors and limits too, and with the screen off it leaves programs only two cores"""
    subprocess.run(["systemctl", "kill", "-s", signal, "zrnperfd"], check=True)


def cool(to):
    """a rest at S-Boot's speeds"""
    end = time.monotonic() + 90
    while heat() > to:
        if time.monotonic() > end:
            stop(f"still above {to} C after 90 seconds of rest")
        time.sleep(1)


def attempt():
    if now() != BOOT or read(P / "send") != "N":
        sys.exit("run it with \"look\" first, right after a start")
    if re.search(r"allowed=\d", read("/run/zguard/state")):
        sys.exit("the heat guard controls the speed already")
    if heat() > 55:
        sys.exit(f"{heat()} C is too warm to begin")
    wanted, supplies = table(), {}
    power_manager("STOP")
    for part in ("system.slice", "user.slice", "init.scope", "machine.slice"):
        cores = Path(f"/sys/fs/cgroup/{part}/cpuset.cpus")
        if cores.exists():
            cores.write_text("0-7")
    threading.Thread(target=renew, daemon=True).start()
    for n, _, _, low, top in GROUPS.values():	# from here on each group runs as fast as its limit
        for name, value in ("scaling_min_freq", low * 1000), ("scaling_max_freq", top * 1000), ("scaling_governor", "performance"):
            Path(f"{C}{n}/{name}").write_text(str(value))
    tell()
    (P / "send").write_text("1")
    time.sleep(0.3)
    if now() != BOOT or faults():
        stop(f"switching it on changed something: {now()}")
    print("requests are sent from now on; still at S-Boot's speeds", flush=True)

    def enough_volts(name, mhz, v):
        mv, least = v[supplies[name]], wanted[name][mhz]
        if mv < least - 7:
            stop(f"{supplies[name]} gives {mv} mV, less than the table says for {mhz} MHz: {least}")
        return mv

    for i, (name, (n, cores, boot, low, top)) in enumerate(GROUPS.items()):
        speeds = [int(v) // 1000 for v in read(f"{C}{n}/scaling_available_frequencies").split()]
        if not set(speeds) <= set(wanted[name]):
            stop(f"{name}: not all of these are in the firmware's table: {speeds}")
        base, warm = work(cores, 700)
        first = volts()
        print(f"--- {name} cores; at S-Boot's {boot} MHz {sum(base) / len(base):.0f} rounds a second")
        # down to the lowest, then up through S-Boot's speed to the top
        for mhz in [s for s in reversed(speeds) if s < boot] + speeds[1:]:
            if heat() > 56:
                go(i, boot)
                cool(53)
            go(i, mhz)
            v = volts()	# first the voltage, then the load
            if mhz == low:	# whose voltage is lower now?
                fell = [b for b in v if v[b] < first[b] - 20]
                if len(fell) != 1:
                    stop(f"at {low} MHz these supplies have changed: {fell or 'none'}: {first} -> {v}")
                supplies[name] = fell[0]
                print(f"    their supply is {fell[0]}")
            has = f"{enough_volts(name, mhz, v):6.1f} mV" if name in supplies else ""
            got, warm = work(cores, 400 if mhz <= boot else 1000, name if mhz == top else None)
            if not same(now()[i], mhz):
                stop(f"it did not stay at {mhz} MHz, the PLL is at {now()[i]}")
            gain = sum(got) / len(got) / (sum(base) / len(base))
            print(f"    {mhz:4d} MHz: PLL {now()[i]:4d}, {has:9s} (table: {wanted[name][mhz]:6.1f}), {gain:4.2f} times the work, {warm}", flush=True)
            if not EMULATED and not 0.6 < gain / (mhz / boot) < 1.5:	# memory does not get faster
                stop(f"{mhz} MHz does {gain:.2f} times the work, not about {mhz / boot:.2f}")
            if read(P / "stopped") != "N" or faults():
                stop("a request failed")
        go(i, boot)

    print("--- all eight cores in the heat guard's steps, for two seconds or until it is too warm")
    for step in range(12, -1, -2):
        cool(53)
        limit[:] = [boot + (top - boot) * (12 - step) // 12 for _, _, boot, _, top in GROUPS.values()]
        want = [max(s for s in wanted[name] if s <= m) for name, m in zip(GROUPS, limit)]
        tell()
        time.sleep(0.1)
        v = volts()
        has = [enough_volts(name, mhz, v) for name, mhz in zip(GROUPS, want)]
        got, warm = work("01234567", 2000, f"step-{step}", REST_AT if step >= 8 else REST_AT - 6)	# a degree a millisecond
        if not all(map(same, now(), want)):
            stop(f"asked for {want} MHz, the PLLs are at {now()}")
        limit[:] = BOOT
        tell()
        print(f"    step {step:2d}: {want} MHz, {has} mV, {sum(got):5.0f} rounds a second, {warm}", flush=True)
    time.sleep(1)
    if now() != BOOT or faults():
        stop(f"afterwards the PLLs are at {now()}")

    print("--- and when nobody allows it any more")
    limit[:] = [g[4] for g in GROUPS.values()]
    tell()
    time.sleep(0.5)
    high = now()
    ending.set()	# as if this script had died
    time.sleep(4.5)
    quiet = [l for l in subprocess.run(["dmesg"], capture_output=True, text=True).stdout.splitlines() if "no word from the heat guard" in l]
    if not all(same(a, g[4]) for a, g in zip(high, GROUPS.values())) or now() != BOOT or not quiet:
        stop(f"the driver did not fall back by itself: {high} -> {now()}")
    print(f"    {high} -> {now()} by itself")
    for n, *_ in GROUPS.values():
        Path(f"{C}{n}/scaling_governor").write_text("schedutil")
    print(f"the slowest change took {read(P / 'slowest_us')} us; the warmest was {warmest[0]} C\nSPEED_TRIAL_OK")


def off():
    for m in ("f62_cpufreq", "acpm-protocol", "exynos-mailbox"):
        subprocess.run(["rmmod", m], check=True)
    print("unloaded")


if len(sys.argv) != 2 or sys.argv[1] not in ("look", "try", "off"):
    sys.exit(__doc__)
try:
    {"look": look, "try": attempt, "off": off}[sys.argv[1]]()
except (KeyboardInterrupt, Exception):
    if P.exists():
        back()
    raise
finally:
    if sys.argv[1] == "try":
        power_manager("CONT")
