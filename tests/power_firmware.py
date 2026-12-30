"""power-firmware.c, the stand-in for the F62's power firmware, for the two tests that start
an emulated phone with it: run-emulator.py --speed and test-system.py."""
import struct
import subprocess
from pathlib import Path

# where it is: memory QEMU has and Linux is not told of
BASE, SIZE = 0x50000000, 0x200000
PLACES = {0x02039000: 0x50000000, 0x15900000: 0x50040000, 0x1D020000: 0x50050000, 0x1D030000: 0x50060000, 0x1D120000: 0x50070000,
          0x1A240000: 0x500A0000}
# all that may be asked for, by the firmware's number for the group of cores, the memory, the buses or the display, in MHz
SPEEDS = {2: "442 546 650 806 949 1053 1157 1300 1456 1586 1742 1846 1950",
          3: "507 650 754 845 962 1066 1222 1404 1508 1586 1690 1794 1898 2002 2106 2210 2314 2400",
          4: "520 624 728 819 936 1040 1144 1248 1378 1456 1560 1664 1820 1976 2080",
          0: "421 546 676 845 1014 1352 1539 1794 2093", 1: "200 267 400 534", 6: "333 534"}
SPEEDS = {d: [int(v) * 1000 for v in s.split()] for d, s in SPEEDS.items()}
BOOT = [1053000, 1222000, 1378000, 2093000, 534000, 534000]	# S-Boot's
# the least the memory may run at with this speed of the big cores (Samsung's), and the buses with this one of the memory (ours)
LEAST = {4: [(1820000, 1014000), (1378000, 845000), (1144000, 676000)], 0: [(1539000, 534000), (1014000, 400000), (676000, 267000)]}


def build(to):
    r = subprocess.run(["aarch64-linux-gnu-gcc", "-static", "-s", "-O2", "-Wall", "-Wextra", "-Werror", "-o", str(to),
                        str(Path(__file__).with_name("power-firmware.c"))], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if r.returncode:
        raise SystemExit(f"power-firmware.c: {r.stdout[-3000:]}")


def move(dtb):
    """the device tree's drivers look for it there"""
    def put(node, name, *values):
        subprocess.run(["fdtput", "-t", "x", str(dtb), node, name, *(f"{v:x}" for v in values)], check=True, stderr=subprocess.DEVNULL)

    put("/soc@0", "ranges", 0, 0, 0, 0x60000000)	# was up to 0x20000000
    put("/soc@0/sram@2039000", "reg", PLACES[0x02039000], 0x30000)
    put("/soc@0/mailbox@15900000", "reg", PLACES[0x15900000], 0x1000)
    put("/firmware/power-management/memory-speed", "ztos,clocks", PLACES[0x1A240000])
    for group, name in (("small", "ztos,pll"), ("small", "ztos,pll-mux"), ("small", "ztos,pll-alt"), ("middle", "ztos,pll"), ("big", "ztos,pll")):
        node = f"/firmware/power-management/dvfs/{group}"
        a = int(subprocess.run(["fdtget", "-t", "x", str(dtb), node, name], check=True, capture_output=True, text=True).stdout, 16)
        put(node, name, PLACES[a & ~0xFFFF] + (a & 0xFFFF))


def chip(memory):
    """what came for the power chip: the messages that should never have, and for each time the motor ran when it began and ended, in ms"""
    count = struct.unpack_from("<I", memory, 0x8001C)[0]
    asked = [struct.unpack_from("<5I", memory, 0x180000 + 32 * i) for i in range(min(count, 4096))]	# when, and the four words
    looks = {(p, r, 0, 0) for p, r in ((0, 0), (1, 0x21), (1, 0x24), (1, 0x27))} | {(2, 0, 3, 4), (2, 5, 3, 7)}
    sets = {(2, 2, 2, v | v << 8) for v in (1, 2)} | {(2, 0, 1, 2), (2, 3, 2, 0xF0F0)} | {(1, 0x60, 2, v) for v in (0xC0C0, 0xC000, 0x3F3C)}
    bad, runs, on = [], [], None
    for when, a, b, c, d in asked:
        what = (a >> 8 & 0xFF, a & 0xFF, b & 0xFF, b >> 8)
        t = [*c.to_bytes(4, "little"), *d.to_bytes(4, "little")]
        time = what == (2, 5, 4, 7) and t[0] < 60 and t[1] < 60 and (t[2] & 0x1F) < 24 and t[2] >> 5 == (2 if (t[2] & 0x1F) > 11 else 0) and \
            t[3] in (1, 2, 4, 8, 16, 32, 64) and 0 < t[4] < 32 and 0 < t[5] < 13 and t[6] < 100 and not t[7]
        if a >> 22 or not a >> 16 or not (time or what in looks | sets and not c and not d):
            bad.append((when, hex(a), hex(b), hex(c), hex(d)))
        if what[:3] == (1, 0x60, 2) and b >> 16 == 0xC0:
            if what[3] == 0xC0C0 and on is None:
                on = when
            elif what[3] == 0xC000 and on is not None:
                runs.append((on, when))
                on = None
    return count, bad, runs + ([(on, None)] if on is not None else [])


def pause(memory):
    """the longest the stand-in did not get to look for messages, and when. Linux waits 100 ms for an answer."""
    return "its longest pause was %d ms, %.1f s after the start" % (lambda p, at: (p, at / 1000))(*struct.unpack_from("<2I", memory, 0x80010))


def least(group, khz):
    return next((v for start, v in LEAST[group] if khz >= start), 0)


def order(memory):
    """was the memory ever too slow for the big cores, or were the buses for the memory? Also how many messages were for these two"""
    count = struct.unpack_from("<I", memory, 0x80004)[0]
    now, wrong, n = {4: BOOT[2], 0: BOOT[3], 1: BOOT[4]}, [], 0
    for i in range(min(count, 8192)):
        when, a, khz, _, _, mode = struct.unpack_from("<6I", memory, 0x100000 + 32 * i)
        if a & 0x3F in now and not mode:
            now[a & 0x3F] = khz
            n += a & 0x3F != 4
            if now[0] < least(4, now[4]) or now[1] < least(0, now[0]):
                wrong.append((when, a & 0x3F, khz, dict(now)))
    return n, wrong


def judge(memory):
    """how many messages came, those that should never have, and what the PLLs run at now, in kHz; the last three are memory, buses, display"""
    word = lambda a: struct.unpack_from("<I", memory, a)[0]
    count = word(0x80004)
    asked = [struct.unpack_from("<5I", memory, 0x100000 + 32 * i) for i in range(min(count, 8192))]	# when, and the four words
    bad = [m for m in asked if m[1] & ~0x3F003F or not m[1] >> 16 or m[2] not in SPEEDS.get(m[1] & 0x3F, ()) or m[3] or m[4]]
    pll = lambda v: 26000 * (v >> 16 & 0x3FF) // ((v >> 8 & 0x3F) << (v & 7)) if v >> 31 else 0
    top = lambda *offsets: tuple(word(0xA0000 + o) & 0x03FF3F0F for o in offsets)	# as the table in power-firmware.c has it
    speeds = {(0x11F0400, 0, 0): 2093000, (0x11F0400, 1, 0): 1794000, (0x11F0400, 2, 0): 1539000, (0x11F0400, 4, 0): 1352000, (0x0EA0300, 1, 1): 1014000,
              (0x0C30300, 1, 1): 845000, (0x09C0300, 1, 1): 676000, (0x07E0300, 1, 1): 546000, (0x1030401, 1, 1): 421000}
    return count, bad, [pll(word(0x50100 if word(0x51008) & 1 else 0x50160)), pll(word(0x60120)), pll(word(0x70120)), speeds.get(top(0x120, 0x1028, 0x1824), 0),
                        {(0, 0): 534000, (2, 0): 400000, (0, 1): 267000, (2, 1): 200000}.get(top(0x100C, 0x1808), 0),
                        {(3, 0, 0): 534000, (1, 1, 1): 333000}.get(top(0x1040, 0x1000, 0x18C4), 0)]
