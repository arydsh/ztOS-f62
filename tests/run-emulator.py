#!/usr/bin/env python3
"""Start the built loader, kernel and rescue shell in QEMU and read what they leave behind.

  run-emulator.py --qemu <folder QEMU was unpacked in> --work <build folder> --out <folder>
                  [--panic | --storage | --touch | --ztos | --speed | --memory | --battery | --graphics]

QEMU cannot imitate the F62's chip. This uses its generic "virt" board, with
memory where the F62 has it, and changes a copy of the device tree in the three
places a kernel cannot do without there: the interrupt controller, the timer's
rate and the way firmware is called. Every other Exynos address reads as all
ones and ignores writes.

So this shows whether loader, kernel, screen text, startup scripts and crash log
work together. It says nothing about the F62's USB, keys, power or bootloader.

--panic makes the kernel crash on purpose, to see what recovery would find.

--storage is for the storage image. It runs zufs, which nobody types here, with
the phone's register values in place of the all-ones for its clock checks. The
real driver then loads, finds no controller, and has to give up without harm.

--touch is for the touch image. A test module (touch-chip.c) takes the place of
the I2C driver and behaves like the touchscreen, and fake-power.sh like the power
chip. touch-scenario.sh then has ztouch start and stop it in every way, and draws
on the screen with two fingers. The kernel's touchscreen driver is the real one.

--ztos is for the image that starts ztOS, with eight processor cores and memory in all
the places the F62 has it. Its storage is as in --storage, so there is no ztOS to be
found: it has to end in the rescue shell. test-system.py goes on from there. The drivers for
Wi-Fi and Bluetooth are loaded as f62-wifi and f62-bluetooth do it. Neither finds a chip.

--speed is for the same image. power-firmware.c stands in for the phone's power firmware
(APM), and speed-scenario.sh takes the image's drivers for the processor's speed through
every situation, up to a restart. Every message to the firmware is looked at.

--memory is for the same image and has the same stand-in. memory-scenario.sh takes the driver for
the speed of memory and buses through every situation, up to a restart, and before that the one for
the parts that rest, which writes to rest-chip.c and not to the chip. memory-callers.c tells the first
what the drivers of the graphics chip and the storage would.

--battery is for the same image. battery-chip.c, in the same test module as the touchscreen,
stands in for the charger chip, the battery, the cable and the temperature sensors.
battery-scenario.sh takes the image's driver through every situation, up to an empty battery.
The chip looks at every write, and measures how long the battery got current when it must not.

--graphics is for the same image. display-chip.c stands in for the display controller and the
panel, and page-test.c is a program that shows pictures. graphics-scenario.sh takes the
screen's driver through every situation; that of the graphics chip has to see that there is
none. What the pictures are is read from the memory the screen would show.
"""
import argparse
import atexit
import gzip
import json
import lzma
import os
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from pathlib import Path

SBOOT_LOADS_AT = 0x80080000
SCREEN, WIDTH, HEIGHT = 0xCA000000, 1080, 2400
CRASH, LOG, PART = 0xEB308000, 0xEB30C000, 0x4000	# as LineageOS's kernel splits the area
GIC = "/soc@0/interrupt-controller@10101000"

ap = argparse.ArgumentParser()
for a in ("qemu", "work", "out"):
    ap.add_argument(f"--{a}", required=True, type=Path)
how = ap.add_mutually_exclusive_group()
how.add_argument("--panic", action="store_true")
how.add_argument("--storage", action="store_true")
how.add_argument("--touch", action="store_true")
how.add_argument("--ztos", action="store_true")
how.add_argument("--speed", action="store_true")
how.add_argument("--memory", action="store_true")
how.add_argument("--battery", action="store_true")
how.add_argument("--graphics", action="store_true")
ap.add_argument("--seconds", type=int, help="give up after this long (75, with --speed, --memory, --battery and --graphics 150)")
args = ap.parse_args()
to_the_end = args.speed or args.memory or args.battery or args.graphics	# until the phone restarts or switches itself off
args.seconds = args.seconds or (150 if to_the_end else 75)
out = args.out.resolve()
out.mkdir(parents=True, exist_ok=True)
stage = args.work / "uniloader-stage"
here = Path(__file__).resolve().parent
sys.dont_write_bytecode = True
sys.path.insert(0, str(here))
import graphics_chip as graphics  # noqa: E402
import power_firmware as firmware  # noqa: E402


def check(cond, what, detail=""):
    print(("ok     " if cond else "FAIL   ") + what + ("" if cond else f": {detail}"))
    if not cond:
        check.failed = True


check.failed = False


def with_files(cpio, change):
    """a newc archive with the contents of some files changed: path -> function of the old content"""
    new, at, left = bytearray(), 0, dict(change)
    while True:
        f = [int(cpio[at + 6 + 8 * i:at + 14 + 8 * i], 16) for i in range(13)]
        name, body = cpio[at + 110:at + 110 + f[11]], (at + 110 + f[11] + 3) & ~3
        data = cpio[body:body + f[6]]
        magic, at = cpio[at:at + 6], (body + f[6] + 3) & ~3
        path = "/" + name.rstrip(b"\0").decode().lstrip("/")
        if path in left:
            data = left.pop(path)(data)
        f[6] = len(data)
        new += magic + b"".join(b"%08X" % x for x in f) + name
        new += bytes(-len(new) % 4) + data
        new += bytes(-len(new) % 4)
        if path == "/TRAILER!!!":
            if left:
                sys.exit(f"run-emulator: not among the startup files: {sorted(left)}")
            return bytes(new)


def test_chip():
    """touch-chip.c and battery-chip.c, compiled for the kernel in the image"""
    kout, d = next(args.work.resolve().glob("linux-*/out-f62")), out / "chip"
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir()
    for c in ("touch-chip.c", "battery-chip.c"):
        shutil.copy(here / c, d)
    (d / "Makefile").write_text("obj-m := i2c-exynos5.o\ni2c-exynos5-y := touch-chip.o battery-chip.o\n")
    r = subprocess.run(["make", "-C", str(kout / "source"), f"O={kout}", "ARCH=arm64", "CROSS_COMPILE=aarch64-linux-gnu-", f"M={d}", "modules"],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=dict(os.environ, LC_ALL="C"))
    if r.returncode or "warning:" in r.stdout:
        sys.exit(f"run-emulator: the pretend chips: {r.stdout[-3000:]}")
    subprocess.run(["aarch64-linux-gnu-strip", "--strip-debug", str(d / "i2c-exynos5.ko")], check=True)
    return (d / "i2c-exynos5.ko").read_bytes()


# --- a copy of the loader whose device tree fits QEMU's board ----------------------
loader, dtb = (stage / "uniLoader").read_bytes(), (stage / "blob/dtb").read_bytes()
test_dtb = out / "test.dtb"
test_dtb.write_bytes(dtb)
put = lambda *a: subprocess.run(["fdtput", *a[:-1], *a[-1].split("|")], check=True, stderr=subprocess.DEVNULL)
put("-t", "x", str(test_dtb), GIC, "reg", "8000000|1000|8010000|2000|8030000|2000|8040000|2000")
put("-t", "s", str(test_dtb), "/psci", "method", "hvc")
put("-d", str(test_dtb), "/timer", "clock-frequency")
if args.ztos or to_the_end:	# QEMU numbers its cores without a gap
    put("-t", "x", str(test_dtb), "/cpus/cpu@100", "reg", "6")
    put("-t", "x", str(test_dtb), "/cpus/cpu@101", "reg", "7")
if args.speed or args.memory:
    firmware.move(test_dtb)
new = test_dtb.read_bytes()
at = loader.find(dtb)
if at < 0 or len(new) > len(dtb):
    sys.exit("run-emulator: the device tree cannot be put into the loader")
test = loader[:at] + new.ljust(len(dtb), b"\0") + loader[at + len(dtb):]
if args.panic:
    a, b = b" zboot.muic=usb", b" zboot.dump=5  "
    if len(a) != len(b) or a not in test:
        sys.exit("run-emulator: the kernel's command line was not found")
    test = test.replace(a, b)
change = {}
if args.storage or args.ztos:
    init = (here / "storage-init.sh").read_bytes()
    devmem = re.search(rb"^devmem\(\) \{.*?^\}\n", init, re.S | re.M).group(0)	# the phone's values
    change = {"/bin/zufs": lambda d: d.replace(b"\n", b"\n" + devmem, 1)}
    if args.storage:	# in the other image pre-root starts it
        change["/etc/zboot/pre-usb"] = lambda d: d + b"(sleep 2; zufs) > /dev/null 2>&1 &\n"
    if args.ztos:
        change["/etc/zboot/pre-usb"] = lambda d: d + b'''(
add() { insmod $1.ko $2 && loaded="$loaded $1" || echo "radio-test: $1 was not loaded" > /dev/kmsg; }
loaded=
cd /lib/modules/zboot/wifi
add pcie-exynos9820; rmmod pcie_exynos9820
for m in cfg80211 brcmutil brcmfmac brcmfmac-wcc; do add $m; done
add pcie-exynos9820 dry=0
cd ../bluetooth
for m in exynos-usi samsung_tty bluetooth rfcomm bnep btbcm hci_uart; do add $m; done
echo "radio-test: $(echo $loaded | wc -w) loaded, $(ls -d /sys/bus/serial/devices/*-0 /sys/class/bluetooth/hci0 /sys/class/net/w* 2> /dev/null | xargs)" > /dev/kmsg
) > /dev/null 2>&1 &
'''
if args.touch:
    chip, fake = test_chip(), (here / "fake-power.sh").read_bytes()
    scenario = (here / "touch-scenario.sh").read_bytes()
    change = {
        "/bin/zpower": lambda d: d.replace(b"\n", b"\n" + fake, 1),
        "/bin/ztouch": lambda d: d.replace(b"\n", b"\n" + fake, 1),
        "/lib/modules/zboot/i2c-exynos5.ko": lambda d: chip,
        "/etc/zboot/pre-usb": lambda d: d + b"(\n" + fake + scenario + b") > /run/scenario.out 2>&1 &\n"}
if args.speed:
    firmware.build(out / "power-firmware")
    program, scenario = (out / "power-firmware").read_bytes(), (here / "speed-scenario.sh").read_bytes()
    change = {"/bin/ztouchtest": lambda d: program,
              "/etc/zboot/pre-usb": lambda d: d + b"(\n" + scenario + b") > /run/scenario.out 2>&1\n"}
if args.memory:
    firmware.build(out / "power-firmware")
    program, scenario = (out / "power-firmware").read_bytes(), (here / "memory-scenario.sh").read_bytes()
    callers = graphics.callers(next(args.work.resolve().glob("linux-*/out-f62")), out / "callers")
    resting = graphics.resting(next(args.work.resolve().glob("linux-*/out-f62")), out / "resting")
    change = {"/bin/ztouchtest": lambda d: program, "/lib/modules/zboot/graphics/f62_display.ko": lambda d: callers,
              "/lib/modules/zboot/rest/f62_rest.ko": lambda d: resting,
              "/etc/zboot/pre-usb": lambda d: d + b"(\n" + scenario + b") > /run/scenario.out 2>&1\n"}
if args.battery:
    chip, scenario = test_chip(), (here / "battery-scenario.sh").read_bytes()
    change = {"/lib/modules/zboot/i2c-exynos5.ko": lambda d: chip,
              "/etc/zboot/pre-usb": lambda d: d + b"(\n" + scenario + b") > /run/scenario.out 2>&1\n"}
if args.graphics:
    kout = next(args.work.resolve().glob("linux-*/out-f62"))
    chip, program = graphics.display(kout, out / "chip"), graphics.program("page-test", out / "page-test")
    scenario = (here / "graphics-scenario.sh").read_bytes()
    change = {"/lib/modules/zboot/graphics/f62_display.ko": lambda d: chip, "/bin/ztouchtest": lambda d: program,
              "/etc/zboot/pre-usb": lambda d: d + b"(\n" + scenario + b") > /run/scenario.out 2>&1\n"}
if change:
    packed = next(args.work.glob("linux-*/out-f62/usr/initramfs_inc_data")).read_bytes()
    files = with_files(gzip.decompress(packed), change)
    # smaller than before, because the kernel takes zeros after it but nothing longer
    files = lzma.compress(files, check=lzma.CHECK_CRC32, filters=[{"id": lzma.FILTER_LZMA2, "preset": 9, "dict_size": 4 << 20}])
    if test.count(packed) != 1 or len(files) > len(packed):
        sys.exit("run-emulator: the startup files cannot be changed")
    test = test.replace(packed, files.ljust(len(packed), b"\0"))
(out / "loader.bin").write_bytes(test)

# --- run it ------------------------------------------------------------------------
# For the phone's memory, which is read once a second. QEMU holds the whole phone until such a file
# is written: on the disk, behind the gigabytes of other tests, that took seconds. This is memory.
shm = Path(tempfile.mkdtemp(prefix="run-emulator.", dir="/dev/shm"))
atexit.register(shutil.rmtree, shm, True)
sock = out / "qmp.sock"
sock.unlink(missing_ok=True)
root = args.qemu / "usr"
env = dict(os.environ, LD_LIBRARY_PATH=str(root / "lib/x86_64-linux-gnu"))
# up to 0xa40000000, as the F62's memory needs it; this computer only spends what is written to
machine = (["-object", "memory-backend-ram,id=ram,size=40G,reserve=off", "-M", "virt,gic-version=2,memory-backend=ram", "-smp", "8", "-m", "40G"]
           if args.ztos or to_the_end else ["-M", "virt,gic-version=2", "-smp", "1", "-m", "4G"])
qemu = subprocess.Popen(
    [str(root / "bin/qemu-system-aarch64"), "-L", str(root / "share/qemu"), *machine, "-cpu", "cortex-a55", "-nodefaults", "-display", "none",
     "-action", "reboot=shutdown,shutdown=pause" if to_the_end else "reboot=shutdown",
     "-device", f"loader,file={out}/loader.bin,addr={SBOOT_LOADS_AT:#x},force-raw=on",
     "-device", f"loader,addr={SBOOT_LOADS_AT:#x},cpu-num=0",
     "-qmp", f"unix:{sock},server=on,wait=off"],
    env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)


class Qmp:
    def __init__(self):
        self.s = socket.socket(socket.AF_UNIX)
        for _ in range(100):
            try:
                self.s.connect(str(sock))
                break
            except OSError:
                if qemu.poll() is not None:
                    sys.exit(f"run-emulator: QEMU stopped: {qemu.stdout.read()}")
                time.sleep(0.1)
        self.f = self.s.makefile("rw")
        self.f.readline()
        self.do("qmp_capabilities")

    def do(self, cmd, **a):
        self.f.write(json.dumps({"execute": cmd, "arguments": a}) + "\n")
        self.f.flush()
        while True:
            r = json.loads(self.f.readline())
            if "return" in r or "error" in r:
                return r

    def memory(self, addr, size):
        p = shm / "mem.bin"
        r = self.do("pmemsave", val=addr, size=size, filename=str(p))
        if "error" in r:
            sys.exit(f"run-emulator: {r['error']}")
        d = p.read_bytes()
        p.unlink()
        return d


def part(d):
    """What persistent_ram_save_old() keeps of one part of the crash-log area."""
    sig, start, size = struct.unpack_from("<III", d)
    if sig != 0x43474244 or size > len(d) - 12 or start > size:
        return b""
    return d[12 + start:12 + size] + d[12:12 + start]


def png(raw, path, line=4 * WIDTH):
    if line != 4 * WIDTH:
        raw = b"".join(raw[y * line:][:4 * WIDTH] for y in range(HEIGHT))
    rgb = bytearray(3 * WIDTH * HEIGHT)
    rgb[0::3], rgb[1::3], rgb[2::3] = raw[2::4], raw[1::4], raw[0::4]
    rows = b"".join(b"\0" + rgb[y * 3 * WIDTH:(y + 1) * 3 * WIDTH] for y in range(HEIGHT))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", WIDTH, HEIGHT, 8, 2, 0, 0, 0)) +
                     chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))


try:
    q = Qmp()
    t0, done, seen = time.time(), False, ""
    goal = ("Kernel panic - not syncing: sysrq" if args.panic else "zufs: STOP: no disk appeared within 15 s" if args.storage
            else "touch-test: END" if args.touch else "speed-test: END" if args.speed else "memory-test: END" if args.memory
            else "battery-test: END" if args.battery
            else "graphics-test: END" if args.graphics
            else "rescue shell: the storage did not start: zufs: STOP: no disk appeared within 15 s" if args.ztos
            else "rescue shell: requested on the command line")
    machine_facts = None
    settle = None
    first_text = None
    script = False
    drawn = None
    while time.time() - t0 < args.seconds and qemu.poll() is None:
        time.sleep(1)
        seen = part(q.memory(LOG, PART)).decode("utf-8", "replace")
        if seen and first_text is None:
            first_text = time.time() - t0
        script = script or "zboot on " in seen	# the log keeps only the last 32 KB
        machine_facts = machine_facts or re.search(r"cpus online: (\S+)  mem: (\d+) MB", seen)
        if args.touch and drawn is None and "touch-test: STROKES" in seen:
            drawn = q.memory(SCREEN, WIDTH * HEIGHT * 4)	# the test program shows it for 3 s more
        shows = re.search(r"graphics-test: PICTURE (\w+)", seen)
        if shows and drawn is None:
            drawn = q.memory(int(shows[1], 16), graphics.LINE * HEIGHT)	# here as well
        if to_the_end:	# there QEMU stops and keeps everything
            if not q.do("query-status")["return"]["running"] or "end Kernel panic" in seen or (not seen and time.time() - t0 > 20):
                break
            continue
        if goal in seen and settle is None:
            settle = time.time() + (3 if args.panic or args.storage or args.touch else 13)	# the shell waits 10 s for USB first
        if settle and time.time() > settle:
            break
    took = time.time() - t0
    screen = q.memory(SCREEN, WIDTH * HEIGHT * 4)
    crash, log = part(q.memory(CRASH, PART)), part(q.memory(LOG, PART)).decode("utf-8", "replace")
    apm = q.memory(firmware.BASE, firmware.SIZE) if args.speed or args.memory else b""
    text = re.search(r"graphics-test: TEXT (\w+)", log)
    text = q.memory(int(text[1], 16), graphics.LINE * HEIGHT) if text else b""
    q.do("quit")
finally:
    if qemu.poll() is None:
        try:
            qemu.wait(5)
        except subprocess.TimeoutExpired:
            qemu.kill()

png(screen, out / "screen.png")
(out / "log.txt").write_text(log)
(out / "crash.txt").write_bytes(crash)
lit = sum(1 for i in range(0, len(screen), 4 * 97) if screen[i:i + 3] != b"\0\0\0")
print(f"ran {took:.0f} s; first kernel text after {first_text or 0:.0f} s; results in {out}")
check(bool(log), "the loader started the kernel, and its log is where recovery looks for it", "no log")
check(lit > 200, "there is text on the screen", f"{lit} lit points")
check(script or args.panic or args.storage or args.touch or to_the_end, "the startup script ran", log[-300:])
check(goal in log, f"reached: {goal}", log[-600:])
bad = [l for l in log.splitlines() if re.search(r"Unable to handle|Internal error|BUG:|WARNING:|Oops", l)]
check(not bad, "no kernel fault on the way", bad[:3])
if args.panic:
    head = crash[:60].decode("ascii", "replace")
    check(re.match(r"====\d+\.\d+-D\n", head) is not None, "the crash record has the header LineageOS's kernel expects", repr(head))
    check(b"sysrq" in crash and len(crash) > 8000, f"it holds the last {len(crash)} bytes before the crash", len(crash))
else:
    check(not crash, "no crash record", crash[:80])
if args.ztos:
    cores, mb = machine_facts.groups() if machine_facts else ("?", "0")
    check(cores == "0-7" and 7000 < int(mb) < 8082, f"all eight cores run, with {mb} MB of memory", (cores, mb))
    check("pre-root: starting the storage, read-only" in log and "setrw" not in log and "may be written" not in log,
          "nothing was opened for writing", log[-600:])
    radio = [l for l in log.splitlines() if re.search(r"radio-test|pcie-exynos9820|Unknown symbol|hci0|exynos-usi|108[0-9a-f]*\.serial|cfg80211|brcm", l)]
    check("radio-test: 13 loaded, /sys/bus/serial/devices/serial0-0 /sys/class/bluetooth/hci0" in log and "Unknown symbol" not in log,
          "the drivers for Wi-Fi and Bluetooth fit this kernel, in the order they are loaded", radio[-12:])
if args.storage or args.ztos:
    tick = re.search(r"ufs.*unipro mclk (\d+) Hz, S-Boot's 1 us tick (\d+)", log)
    check("zufs: insmod" in log, "zufs found every clock running and loaded the driver", log[-600:])
    check(tick is not None and tick[1] == "166562500", "the driver found its node, registers, clocks and the two system blocks",
          [l for l in log.splitlines() if "ufs" in l][-8:])
    check("ufshcd_pltfrm_init failed: -22" in log, "with no controller there, it gave up", log[-600:])
if args.touch:
    res = [l.split("|") for l in re.findall(r"touch-test: (\w+\|.*)$", log, re.M)]
    got = {r[0]: r[1:] for r in res}

    def ran(name, what, *want):
        """end, questions to the power chip, changes in it, its two registers, driver attached?, last words"""
        have = got.get(name, [])
        check(len(have) == 6 and have[:5] == list(map(str, want[:5])) and want[5] in have[5], what, have)

    off, on = "44 48", "236 240"	# 0x2c 0x30, 0xec 0xf0
    check(got.get("held") == ["held-back", "no", "yes"], "the bus driver takes the USB switch's bus and leaves the touchscreen's alone", got.get("held"))
    ran("top_gate_off", "a clock off at the top: stops", 1, 0, 0, off, "no", "STOP: cmu_top.gate.peric0_bus is off")
    check(got.get("unread") == ["0"], "and does not read the block behind it", got.get("unread"))
    ran("gate_off", "the bus clock off: stops", 1, 0, 0, off, "no", "STOP: cmu_peric0.gate.usi03_pclk is off")
    ran("clock_fast", "a clock that is too fast: stops", 1, 0, 0, off, "no", "STOP: that is not the 200 MHz")
    check(got.get("still_held") == ["held-back", "no", "0"], "until here nothing was written and the bus is still held back", got.get("still_held"))
    ran("look_silent", "look, chip without power: no answer, and the power chip is not asked", 1, 0, 0, off, "no", "no answer from the chip")
    check(got.get("pins") == ["0x4 0x220000 0x11001111 0x22002222 0x0"], "the bus is set up, only its own bits changed", got.get("pins"))
    check(got.get("written") == ["0x1042101c 0x10430020 0x10430028 0x1043002c 0x104b00c4"], "by writing those five registers only", got.get("written"))
    ran("not_started", "the test program needs the touchscreen", 1, 0, 0, off, "no", "no touchscreen")
    ran("on", "on: supplies switched on, the real driver attached", 0, 4, 2, on, "yes", "the touchscreen is on")
    check(got.get("autoprobe") == ["1"], "new chips on other buses get their drivers as usual", got.get("autoprobe"))
    end, said = (got.get("test") or ["", ""])[:2]
    check(end == "0" and "4 touches, 4 lifted, up to 2 fingers together" in said and "x 607..3489, y 444..3652" in said and
          "squares: top-left top-right bottom-left bottom-right middle; 1 touches beside the white one;TOUCH_OK" in said,
          "two fingers drawn across the screen are counted right, and one in the wrong square", (end, said))
    ran("on_twice", "on a second time: nothing to do", 0, 0, 0, on, "yes", "already on")
    ran("off", "off: driver detached, supplies off", 0, 2, 2, off, "no", "off (mode 0)")
    ran("on_again", "on again", 0, 4, 2, on, "yes", "the touchscreen is on")
    ran("restart", "start message already read: restarts the chip, then attaches", 0, 0, 0, on, "yes", "the touchscreen is on")
    check(got.get("restarted") == ["1"], "with one restart", got.get("restarted"))
    ran("off2", "off", 0, 2, 2, off, "no", "off (mode 0)")
    ran("boot_loader", "chip without its program: stops, no driver", 1, 4, 2, on, "no", "STOP: it waits in its boot loader")
    ran("off3", "off", 0, 2, 2, off, "no", "off (mode 0)")
    ran("second_start", "chip silent at first: second start works", 0, 10, 6, on, "yes", "the touchscreen is on")
    ran("off4", "off", 0, 2, 2, off, "no", "off (mode 0)")
    ran("never", "chip always silent: gives up after three starts, supplies off", 1, 18, 12, off, "no", "STOP: it does not answer")
    ran("cold", "after a real power-off: Samsung's voltage is set, then as always", 0, 5, 3, on, "yes", "the touchscreen is on")
    ran("off_cold", "off", 0, 2, 2, off, "no", "off (mode 0)")
    ran("volts", "a supply on with another voltage than Samsung's: nothing switched", 1, 2, 0, "44 252", "no", "STOP: its supplies could not be switched on")
    ran("left_on", "supplies left on by the bootloader: the power chip is not even asked", 0, 0, 0, on, "yes", "the touchscreen is on")
    ran("off5", "off leaves them on", 0, 0, 0, on, "no", "the driver is detached")
    check(got.get("faults") == ["0", "0"], "no kernel fault in the whole log, no unknown command to the chip", got.get("faults"))

    check(drawn is not None, "the picture was taken while it was on the screen", "no picture")
    if drawn is not None:
        png(drawn, out / "touch.png")
        at = lambda x, y: drawn[(y * WIDTH + x) * 4:][:3][::-1].hex()
        places = [(60, 160), (820, 160), (60, 2040), (820, 2040), (440, 1100)]
        sides = [at(x + dx, y + 100) for x, y in places for dx in (10, 190)]
        check(set(sides) == {"00c000"}, "all five squares are green, where they should be", sides)
        check((at(160, 260), at(919, 260), at(540, 600)) == ("ff4040", "40a0ff", "303030"), "each finger has its own colour, under the finger",
              (at(160, 260), at(919, 260), at(540, 600)))
if args.speed:
    begin, top, top_pll, lowest = "1053000 1222000 1378000", "1950000 2400000 2080000", "1950000 2400666 2080000", "442000 507000 520000"
    lines = [l.split("|") for l in re.findall(r"speed-test: (\w+\|.*)$", log, re.M)]
    got = {l[0]: l[1:] for l in lines if l[0] != "refuse"}
    refused = {l[1]: l[2:] for l in lines if l[0] == "refuse"}

    def was(name, what, *want):
        check(got.get(name) == [str(w) for w in want], what, got.get(name))

    was("before", "before the drivers are loaded nothing controls the speed", "")
    was("real_time", "Linux would run whatever is urgent at full speed (f62-speed changes that)", 1024)
    check(int(got.get("firmware", ["0"])[0]) > 100, "the firmware's stand-in runs", got.get("firmware"))
    was("loaded", "loaded: three groups of cores, S-Boot's speeds, and nothing sent", 0, "0 1 2 3 4 5 6 7", begin, begin, "N N", 0)
    was("speeds", "the speeds are those of the firmware's table, within the limits", " ".join(str(k) for d in (2, 3, 4) for k in firmware.SPEEDS[d]))
    was("no_guard", "without the heat guard's word it stays at S-Boot's speeds", begin, begin, 0)
    was("as_if", "with it Linux believes in the top speeds, but nothing was sent", top, begin, 0)
    was("real", "send=1: three messages, and the PLLs run at the top", top, top_pll, 3)
    was("renewed", "it stays there as long as the guard says so", top, top_pll)
    was("silent", "3 s without the guard: back to S-Boot's speeds, and it says why", begin, begin, begin, 1)
    was("lower", "the guard can go below them", "806000 845000 819000", "806000 845000 819000")
    was("silent_low", "a guard that falls silent there changes nothing", "806000 845000 819000", "806000 845000 819000")
    was("nonsense", "six kinds of nonsense from the guard are refused", 6, "806000 845000 819000", "806000 845000 819000")
    was("lowest", "0 means the lowest speed", lowest, lowest, lowest)
    was("highest", "and far too much the highest", top, top_pll, top)
    was("every_speed", "each of the 46 speeds is reached", 46, "", top, top_pll)
    idle, load, after = map(int, got.get("schedutil", ["0", "0", "0"]))
    check(520000 <= idle <= 1040000 and load == 2080000 and after <= 1040000, f"schedutil: {idle // 1000} MHz idle, {load // 1000} under load, {after // 1000} afterwards",
          got.get("schedutil"))
    was("one_off", "one big core off: what was only as if is sent as soon as send is 1", top_pll, "1456000 2400000 1040000", "1456000 2400666 1040000",
        "0 1 2 3 4 5 7")
    was("big_off", "with both big cores off their PLL is not read", "1456000 1404000 0", "0 1 2 3 4 5 -")
    was("big_on", "back on, they take the limit set meanwhile", "1456000 1404000 1040000", "1456000 1404000 1040000", "0 1 2 3 4 5 6 7")
    was("deaf", "a PLL that does not follow: it stops after five requests and knows the real speed", "Y", 5, 2080000, top_pll)
    was("after_deaf", "switched off and on it works again", "N", "1950000 2400000 1040000", "1950000 2400666 1040000")
    was("mute", "no answer: the same", "Y", 0, 2080000, top_pll)
    was("late", "the five it could not do are done later", 5, "1950000 2400666 520000")
    was("after_mute", "switched off and on it puts that right", "N", top, top_pll)
    check(got.get("still_good", [])[:3] == ["N", top, top_pll], "and goes on working", got.get("still_good"))
    was("confused", "answers that belong to nothing: stopped as well", "Y", 5)
    was("unloaded", "unloaded at the top: S-Boot's speeds again, and nothing controls them any more", 0, "", top_pll, begin)
    for name, what, why in (("no_volts", "a table without a voltage", "big: the firmware's table makes no sense (-4)"),
                            ("no_top", "a table without the highest speed", "small: the firmware's table makes no sense (-7)"),
                            ("far_table", "a table outside of its memory", "big: the firmware's table makes no sense (-3)"),
                            ("high_start", "a start speed above the limits", "big: starts at 2730000 kHz, outside of the limits"),
                            ("pll_off", "a PLL that is off", "big: the PLL is at 0 kHz, which is not in the table"),
                            ("odd_speed", "a PLL at a speed that is not in the table", "big: the PLL is at 1395333 kHz, which is not in the table")):
        r = refused.get(name, [])
        check(r[:2] == ["0", "0"] and why in r[-1], f"{what}: it does not start, and sends nothing", r)
    was("end", "loaded once more it works; no kernel fault, and only the bell of channel 0 was rung", top, top_pll, "N", 1 << 16, 0)

    # the power chip
    have = got.get("chip", [""] * 6)
    check(have[0] == "0" and have[1] == "chip 12: clock on, motor on" and "f62-powerchip" in have[2] and have[3] in ("0", "1") and abs(int(have[4])) <= 1,
          "the power chip's clock: Linux has its time as soon as the driver is there", have)
    check(have[5] == "3c", "a motor that ran before the restart is switched off and gets Samsung's voltage", have)
    was("set", "the clock is set, and goes on", "", 0, "08 05 04 08 18 02 1b")
    check(got.get("lost", [])[:3] == ["none", "the clock has lost the time (00 03)", ""] and got["lost"][3] in ("0", "1") and got["lost"][4] == "02 f3 08",
          "one that has lost the time says so, and is set up when it is set", got.get("lost"))
    was("not_taken", "one that cannot be set: after three times nobody tries again", "Input/output error," * 3 + "No such device,", "the clock is not set any more")
    was("says_no", "a chip that says no", "none", "could not set the clock (-13)")
    check(got.get("chip_mute", [""])[0] == "none" and "could not set the clock (-" in got["chip_mute"][1], "or nothing: no time, and nobody waits for ever", got.get("chip_mute"))
    check(got.get("again", [""])[0] == "1", "and it is good again when the chip is", got.get("again"))
    was("motor", "eight pulses: the motor ran six times, because two came in the middle of another", 6, "3c")
    was("too_long", "a program that wants 9 s of it: it stops", 7, "3c")
    was("ends", "one that ends in the middle of its pulse: it stops", 8, "3c")
    was("stuck", "a chip that does not switch it off is asked until it does", "fc", "3c", "could not switch the motor (-13)")
    was("removed", "the driver is removed while it runs: it stops, and the clock is gone", "fc", "3c", 0)
    was("no_chip", "no chip that answers: nothing starts", 0, "could not read the chip's number (-62)")
    count, bad, ran = firmware.chip(apm)
    check(got.get("chip_end", ["", "1"])[1] == "0" and count > 60 and not bad, f"no kernel fault; all {count} messages to the power chip were for the clock and the motor",
          [got.get("chip_end"), bad[:5]])
    long = [b - a if b else -1 for a, b in ran]
    # each of the two times a pulse is made of ends with one of the kernel's ticks, 4 ms, or for a long one 256 ms
    want = [14 + 17, 180 + 45, 7 + 12, 7 + 12, 7 + 12, 30 + 20 + 45, 5000, 300 + 22, 400 + 22]
    check(len(long) == 10 and all(w - 5 <= n <= w + (256 if w == 5000 else 25) for w, n in zip(want, long)) and 250 <= long[9] < 420,
          f"it ran for {', '.join(map(str, long))} ms", [want, long])

    count, bad, left = firmware.judge(apm)
    check(100 < count < 8192 and not bad, f"all {count} messages: a group of cores, one of its speeds, a sequence number, and nothing else", bad[:5])
    check(left == firmware.BOOT, "the restart leaves S-Boot's speeds behind", left)
if args.memory:
    lines = [l.split("|") for l in re.findall(r"memory-test: (\w+\|.*)$", log, re.M)]
    got = {l[0]: l[1:] for l in lines if l[0] != "refuse"}
    refused = {l[1]: l[2:] for l in lines if l[0] == "refuse"}
    sboot, slowest, fastest = "2093000 534000 534000", "421000 200000 534000", "2093000 534000 534000"

    def was(name, what, *want):
        check(got.get(name) == [str(w) for w in want], what, got.get(name))

    was("loaded", "loaded: it finds the present speeds in the clocks, and sends nothing", 0, "cores 442000 507000 520000, graphics 0, storage 1, cable 1", sboot,
        "421000,200000,534000", "N N", "memory: 9 speeds from 421000 to 2093000 kHz, told by 4 clocks; S-Boot's is 2093000, now 2093000",
        "buses: 4 speeds from 200000 to 534000 kHz, told by 9 clocks; S-Boot's is 534000, now 534000",
        "display: 2 speeds from 333000 to 534000 kHz, told by 3 clocks; S-Boot's is 534000, now 534000")
    was("as_if", "without send=1 it only counts what it would do", sboot, 0, 2, "some")
    was("slowest", "with it, and nobody at work: 421 and 200 MHz", slowest, "cores 442000 507000 520000, graphics 0, storage 0, cable 0")

    def steps(name, what, *want):
        """the cores' speed, and with it the memory's and the buses' in MHz"""
        have = [tuple(int(n) // 1000 for n in s.split(":")) for s in got.get(name, [""])[0].split()]
        check(have == list(want), what, have)

    steps("big", "the big cores take the memory and the buses with them", (520, 421, 200), (819, 421, 200), (936, 676, 267), (1040, 676, 267), (1144, 845, 267),
          (1248, 845, 267), (1378, 1014, 400), (1664, 1014, 400), (1820, 1539, 534), (1976, 1539, 534), (2080, 2093, 534), (520, 421, 200))
    steps("middle", "so do the middle ones", (507, 421, 200), (962, 421, 200), (1066, 676, 267), (1404, 676, 267), (1508, 1014, 400), (1690, 1014, 400),
          (1794, 1539, 534), (2106, 1539, 534), (2210, 2093, 534), (2400, 2093, 534), (507, 421, 200))
    steps("small", "and the small ones, less", (442, 421, 200), (1300, 421, 200), (1456, 845, 267), (1586, 845, 267), (1742, 1352, 400), (1846, 1352, 400),
          (1950, 1794, 534), (442, 421, 200))
    was("down_again", "afterwards all is slow again", slowest)
    slow, chip, card, cord = (s.replace(" ", "/") for s in (slowest, "1014000 400000 534000", "421000 534000 534000", "421000 400000 534000"))
    was("needs", "graphics chip, storage and cable: fast at once, slow a little later",
        f" graphics=1:{chip}:{chip} graphics=0:{chip}:{slow} storage=1:{card}:{card} storage=0:{card}:{slow} cable=1:{cord}:{cord} cable=0:{cord}:{slow}")
    was("drivers", "the same when the two drivers say it, and there is no third", "1014000 400000 534000", "1014000 534000 534000", "421000 534000 534000", slowest)
    was("least", "how slow it may get can be set, within the limits; nonsense is refused", "676000 267000 333000", fastest, 10, slowest)
    have = got.get("to_and_fro", ["", "99", ""])
    check(have[0] == "1014000 400000 534000" and int(have[1]) == 4 and have[2] == slowest, "ten short uses of the graphics chip change the speed once up and once down", have)
    have = got.get("all_together", ["", "", "0"])
    check(have[:2] == [slowest, "N"] and 0 < int(have[2]) < 10000, f"many changes at the same time: all is well, and the longest took {have[2]} us", have)
    have = got.get("deaf", [""] * 4)
    check(have[0] == "Y" and have[1] == "5" and have[2] == slowest and "nothing more is asked for" in have[3], "clocks that do not follow: it stops after five requests", have)
    was("stays", "and then nothing is sent any more", slowest, 5)
    was("after_deaf", "switched off and on it works again", "1014000 400000 534000", slowest, "N")
    was("mute", "no answer: the same", "Y", 0)
    was("after_mute", "switched off and on it puts that right", slowest, "N")
    was("no_control", "cores nobody controls: 1014 MHz, enough for all S-Boot leaves them at", "1014000 400000 534000", "cores 0 0 0, graphics 0, storage 0, cable 0")
    was("control", "until somebody does", slowest)
    was("unloaded", "send=0 brings S-Boot's speeds at once, and so does unloading", 0, sboot, slowest, "0 0 0")
    was("nobody_there", "without the driver the others work as before", 0, 2080000)
    for name, what, why in (("no_volts", "a table without a voltage", "memory: the firmware's table makes no sense (-4)"),
                            ("other_clock", "a divider that belongs to no speed", "memory: the clocks fit none of its speeds"),
                            ("just_changing", "a selector that never gets ready", "memory: the clocks fit none of its speeds"),
                            ("pll_off", "a PLL that is off", "memory: the clocks fit none of its speeds"),
                            ("too_many", "a table with too many clocks", "memory: the firmware's table makes no sense (-22)"),
                            ("far_list", "a list outside of the table", "memory: the firmware's table makes no sense"),
                            ("no_rate", "a PLL without its rates", "memory: the firmware's table makes no sense (-22)"),
                            ("all_alike", "speeds that cannot be told apart", "buses: the firmware's table makes no sense (-22)"),
                            ("buses_start", "a start speed below the limits", "buses: starts at 100000 kHz, outside of the limits")):
        r = refused.get(name, [])
        check(r[:2] == ["0", "0"] and why in r[-1], f"{what}: it does not start, and sends nothing", r)

    areas = "npu1 npu0 dsps dspm vra2 isplp isphq isppre iva mfc g2d"
    nothing, settings, fewer = "0 0 0 0 0 0", "30 21 19 7 14 3", "18 11 19 7 14 3"	# buses, memories, clocks, cores, display, graphics
    was("rest_nothing", "the parts that rest: without a name nothing is changed", 0, nothing, "", 0, settings, f"{areas} vts aud dpu g3d")
    was("rest_order", "an area others depend on stays on until those are off", "1 1 1", nothing, "", 0)
    was("rest_settings", "all 94 settings are made as in Samsung's kernel, and none twice", 0, settings, "", 0)
    was("rest_all", "the 11 areas nothing uses go off, each after a word to the secure firmware, and take their settings with them", 0, fewer, areas, 0)
    was("rest_again", "once more: nothing is touched that has no power", 0, fewer, areas, 0)
    was("rest_back", "they come back, but not without the one they depend on", "1 0", fewer, areas.replace("npu1 npu0 ", ""), 0)
    was("rest_new", "and get their settings again", 0, "21 11 19 7 14 3", areas.replace("npu1 npu0 ", ""), 0)
    was("rest_undone", "all settings are taken back", 0, nothing, areas.replace("npu1 npu0 ", ""), 0)
    was("rest_refused", "what is used stays on; a wrong name is refused, but not what stands next to it", "1 1 1 1 1 1", 0, 1, nothing,
        areas.replace("npu1 npu0 ", "") + " vts", 0)
    was("rest_stuck", "an area that does not go off is switched on again", 1, "aud is on (0)", nothing, areas.replace("npu1 npu0 ", "") + " vts", 0)
    was("rest_unstuck", "and may be asked again", "0 0", nothing, areas.replace("npu1 npu0 ", ""), 0)
    was("rest_secure", "one the secure firmware does not give stays on", 1, "vts: the secure firmware says no (-1)", nothing, areas.replace("npu1 npu0 ", ""), 0)
    was("rest_not_taken", "a register that does not take its setting is reported", 1, "buses: 21 settings as Samsung has them, but some were not taken",
        "21 0 0 0 0 0", areas.replace("npu1 npu0 ", ""), 0)
    was("rest_start", "named when it is loaded: done in this order, and what cannot be done keeps nothing else from it", 0, "26 0 0 0 0 0", "npu1 npu0 g2d", 0)

    was("end", "loaded once more, with other least speeds, it works; no kernel fault", "546000 200000 333000", "N", 0)

    count, bad, left = firmware.judge(apm)
    check(100 < count < 8192 and not bad, f"all {count} messages: one of the parts, one of its speeds, a sequence number, and nothing else", bad[:5])
    count, bad = firmware.order(apm)
    check(count > 50 and not bad, f"never were the cores too fast for the memory, nor the memory for the buses, in {count} changes", bad[:5])
    check(left == firmware.BOOT, "the restart leaves S-Boot's speeds behind", left)
if args.battery:
    lines = [l.split("|") for l in re.findall(r"battery-test: (\w+\|.*)$", log, re.M)]
    got = {l[0]: l[1:] for l in lines if l[0] not in ("blind", "sees", "wakes")}
    broken = {l[1]: l[2:] for l in lines if l[0] == "blind"}
    woken = {l[1]: l[2:] for l in lines if l[0] == "wakes"}
    again = [l[2] for l in lines if l[0] == "sees"]
    both, soon = "max170xx_battery max77705-charger", 1200	# ms

    def was(name, what, *want, harm=None):
        """harm: the last word is the time the battery got current although it must not, and at most this"""
        have = got.get(name, [])
        if harm is not None:
            have, ms = have[:-1], int(have[-1]) if have and have[-1].isdigit() else 99999
        check(have == [str(w) for w in want] and (harm is None or ms <= harm), what + (f" (after {ms} ms)" if harm else ""), got.get(name))

    was("still", "the emulated phone itself never stood still for a second, or the times below would mean nothing", "")
    was("no_bus_driver", "without the bus it does not start", 19, "")	# "no such device"
    was("no_chip", "nor when nothing answers there", 110, "")	# "timed out", as the bus says it
    was("nothing", "and leaves nothing behind, nor was anything written", "", 0)
    was("loaded", "loaded: a battery and a charger, under the names ztOS knows", 0, both)
    was("look", "level, cycles, temperatures and charge are the chip's", "611 412 250 250 475", "61 250 412 4284000 250", "Charging 1 Good")
    off = [abs(int(n)) for n in got.get("right", ["9 9 99"])[0].split()]
    check(off[0] <= 5 and off[1] <= 5 and off[2] <= 5, "voltage and currents as well", got.get("right"))
    left = "5 1 450 4350 500"	# as S-Boot leaves it: charging, with the watchdog, mA in, mV, mA from the cable
    was("as_if", "charge=0: it says what it would do, and the chip keeps its settings", "0 475 550 4270", left)
    was("as_if_hot", "a hot battery: the same", 4, left, "Charging 1 Overheat")
    was("as_if_out", "cable out: the same", 1, left, "Discharging 0 Good")
    was("as_if_stopped", "S-Boot's watchdog ends the charging, as on the phone: that is what it says", 0, left, "Not charging 1 Good", 11)
    was("only_looked", "not one write, and nothing read that reading changes", 0, 0, left, "")
    was("refused", "six settings outside of this battery's limits are refused", 6, 0)

    for how, what in (("0", "being switched off and on"), ("1", "that too, but only after a sign of life"), ("2", "a sign of life")):
        have = woken.get(how, [])
        check("never" not in have and have[2:] == ["0", "5 1 550 4270 475", "Charging 1 Good", "0"],
              f"charge=1 with the chip stopped like that: it charges again, if what wakes it is {what}", have)
    was("computer", "a computer's port: 475 mA from it, watchdog on", 0, "5 1 550 4270 475", "Charging 1 Good")
    check(got.get("charger", ["never"])[0] != "never" and got["charger"][1:] == ["0", "5 1 1500 4270 1500", "Charging 1 Good"],
          "a charger: 1500 mA", got.get("charger"))
    was("unplugged", "cable out: charging off", 1, "4 1 550 4270 475", "Discharging 0 Good")
    was("computer_that_charges", "a computer that says it gives 1500 mA", 0, "5 1 1500 4270 1500", "Charging 1 Good")
    was("usbc", "a charger that says so by USB-C", 0, "5 1 1500 4270 1500", "Charging 1 Good")
    was("unknown", "a cable that says nothing counts as a computer's", 0, "5 1 550 4270 475", "Charging 1 Good")
    was("weak", "a charger that gives 700 of its 1500 mA: 700 are taken", 0, "5 1 1500 4270 700", "Charging 1 Good", 0)
    was("weak_stays", "and it stays at that", 0, "5 1 1500 4270 700", "Charging 1 Good")
    was("good_again", "until the cable is plugged in anew", 0, "5 1 1500 4270 1500", "Charging 1 Good")
    was("harm_so_far", "up to here the battery got no current it must not get, and no strange access", 0, 0)

    was("hot", "50 °C: off", 4, "4 1 1500 4150 1500", "Not charging 1 Overheat", harm=soon)
    was("warm", "45 °C: up to 4150 mV only", 0, "5 1 1500 4150 1500", "Charging 1 Good", harm=0)
    was("warm_over", "40 °C: 4270 mV again", 0, "5 1 1500 4270 1500", "Charging 1 Good")
    was("cold", "0 °C: off", 5, "4 1 650 4270 1500", "Not charging 1 Cold", harm=soon)
    was("chilly", "5 °C: at most 680 mA", 0, "5 1 650 4270 1500", "Charging 1 Good", harm=0)
    was("charger_hot", "the charger at 65 °C: off", 4, "4 1 1000 4270 1500", "Not charging 1 Good", harm=soon)
    was("well", "25 °C: on", 0, "5 1 1500 4270 1500", "Charging 1 Good")
    was("warm_and_high", "warm and above 4 V: waits", 7, "4 1 1500 4150 1500", "Not charging 1 Good", harm=soon)
    was("well_again", "on again", 0, "5 1 1500 4270 1500", "Charging 1 Good")
    for how, what in (("sensor_battery=4095", "the battery's sensor torn off"), ("sensor_battery=0", "short-circuited"), ("sensor_charger=4095", "the charger's torn off"),
                      ("adc_works=0", "no answer from the ADC"), ("gate_off=1", "the ADC without a clock, and it is not even asked")):
        have = broken.get(how, [])	# if it breaks between two of the five samples, one look sees 80 °C or -15 °C, and the limits follow
        check(have[:1] == ["2"] and have[1].startswith("4 1 ") and have[2] == "Not charging 1 Unknown" and int(have[3]) <= soon, f"{what}: off", have)
    check(len(again) == 5 and "never" not in again, "each time it goes on once that is over", again)
    was("nine_volts", "9 V on the cable: off", 3, "4 1 1500 4270 475", "Not charging 1 Good", harm=soon)
    was("fifteen_volts", "15 V: the chip takes nothing", 3, "4 1 1500 4270 475", "Discharging 1 Good", harm=0)

    check(got.get("forgot", ["never"])[0] != "never", "a chip that lost its settings gets them again", got.get("forgot"))
    was("stuck_voltage", "a lower end voltage that the chip does not take: off", 0, "4 1 1500 4270 1500", "Not charging 1 Good", 0,
        "not charging: the charger does not do what it is told")
    check(got.get("stuck_voltage_over", ["never"])[0] != "never", "on again once it does", got.get("stuck_voltage_over"))
    was("stuck_mode", "a chip that cannot be switched off: its watchdog does it", "5 1 1500 4270 1500", "4 11", 0, 1, harm=2500 + soon)
    check(got.get("stuck_mode_over", ["never"])[0] != "never" and int(got.get("kicked", ["0"])[0]) > 1000 and got["kicked"][1] == "1",
          "then it charges again, and the watchdog had to act once", (got.get("stuck_mode_over"), got.get("kicked")))
    was("no_bus", "no way to the chip: its watchdog ends the charging", 2, "Not charging 1 Unknown", "5 1 1500 4270 1500", 0)
    check(got.get("bus_back", ["never"])[0] != "never" and got["bus_back"][1] == "Charging 1 Good", "it charges again when it answers", got.get("bus_back"))
    was("still_kicked", "and the watchdog gets its sign of life", 2, "0 1")	# once stuck, once without the bus
    level = got.get("full", ["never", "", "", "0"])
    check(level[:3] == ["", "4 1 1500 4270 1500", "Full 1 Good"] and 88 <= int(level[3]) <= 95, f"full at 4270 mV, which is {level[3]} %", level)
    check(got.get("again", ["never"])[0] == "" and int(got["again"][1]) < int(level[3]) - 2, "it charges again when it has lost some", got.get("again"))
    was("full_harm", "nothing it must not get, and no strange access", 0, 0)
    was("gone", "unloaded: charging off, 400 mA for the phone, no watchdog, no supplies", "4 0 1500 4270 400", 0, "")
    was("alone", "and it stays off when a cable comes", "4 0 1500 4270 400", 0)
    was("most", "the most the settings allow: 1800 mA from the cable, 2100 into the battery, 4380 mV", 0, "5 1 2100 4380 1800", "Charging 1 Good")
    was("most_cool", "15 °C: 1750 mA", 0, "5 1 1750 4380 1800", "Charging 1 Good")
    was("most_harm", "without harm", 0, 0)
    was("registers", "it can show 18 registers of the charger, 6 of USB-C, 28 of the gauge", "18 charger 6 usbc 28 gauge 2 gate 6 adc", "15", 0)
    was("end", "no kernel fault", 0)
    end = log[log.find(goal):]
    check(re.search(r"HARDWARE PROTECTION shutdown \(the battery is empty\).*reboot: Power down", end, re.S) and "STILL ON" not in end,
          "an empty battery: the phone switches itself off", end[-900:])
    writes = re.findall(r"battery-chip: (\w\w = \w\w)", end)
    check(writes[-3:] == ["b7 = 04", "c0 = 0f", "ba = d8"] and "c3 = 60" in writes, "and leaves the chip as the boot loader wants it", writes)
if args.graphics:
    lines = [l.split("|") for l in re.findall(r"graphics-test: (\w+\|.*)$", log, re.M)]
    got = {l[0]: l[1:] for l in lines if l[0] != "refused"}
    refused = {l[1]: l[2:] for l in lines if l[0] == "refused"}
    mine = "card1-DSI-1"

    def was(name, what, *want):
        check(got.get(name) == [str(w) for w in want], what, got.get(name))

    def ran(name, what, number, low, high, late):
        """so many pictures, at so many a second, and at most so many of them late"""
        have = re.search(r"(\d+) pictures in \d+ ms, that is ([\d.]+) a second; .*; (\d+) late;$", got.get(name, [""])[0])
        check(have is not None and int(have[1]) == number and low <= float(have[2]) <= high and int(have[3]) <= late,
              what + (f" ({have[2]} a second, {have[3]} late)" if have else ""), got.get(name))

    was("before", "before, the bootloader's one picture is all there is", "card0-Unknown-1")
    for s, what in (("1", "no window on"), ("2", "two windows on"), ("3", "a channel that does not exist"), ("4", "a window of another size"),
                    ("5", "another picture than the bootloader's"), ("6", "a picture in another format")):
        have = refused.get(s, [])
        check(have[:2] == ["card0-Unknown-1", "0 0"] and ("not one window" in have[2] or "does not show S-Boot's" in have[2]),
              f"{what}: it does not start, nothing was written, the old screen stays", have)
    was("loaded", "loaded: it has the screen, and the kernel's text", mine, "exynosdrmfb", 0, "0 0")
    was("stays", "and cannot be unloaded", 1, mine)
    was("rest", "nothing new, nothing sent", 0)
    check(got.get("text", ["0"])[0] in ("1", "2"), "a line of text: a picture is sent", got.get("text"))
    ran("flips", "300 pictures, one at each call of the panel", 300, 58, 60.5, 6)
    check(got.get("flips", [])[1:] == ["0 0", "0", "1080x2400 at 60, 4352 bytes a line"], "none was changed while it was on the screen, every access was right",
          got.get("flips"))
    ran("slow", "a program that needs 20 ms for each gets every second call", 60, 27, 30.5, 60)
    ran("fast_panel", "a panel that calls a little faster", 120, 58, 61.5, 4)
    ran("slow_panel", "or slower", 120, 57, 60, 4)
    same = re.search(r"30 times the same in (\d+) ms", got.get("same", [""])[0])
    check(same is not None and 440 < int(same[1]) < 700, "the same picture 30 times: one at each call", got.get("same"))
    check(got.get("wrong", [""])[0].startswith("refused 5 of 5;5 pictures") and got["wrong"][1:] == ["1", "0"],
          "other sizes, formats and places are refused, and others' memory", got.get("wrong"))
    check(drawn is not None, "the picture was read while it was on the screen", "no picture")
    if drawn is not None:
        png(drawn, out / "graphics.png", graphics.LINE)
        at = lambda x, y: drawn[y * graphics.LINE + x * 4:][:3][::-1].hex()
        have = [at(10, 10), at(1070, 10), at(10, 2390), at(1070, 2390), at(540, 1200), at(0, 1200), at(1079, 1200)]
        check(have == ["ff0000", "00ff00", "0000ff", "ffff00", "404040", "ffffff", "ffffff"], "it is the right one, colours and lines as they should be", have)
    level = lambda n: round((29336 + 70664 * n // 511) ** 3 * 1023 / 10 ** 15)	# even steps for the eye, 10 to 420 nits
    was("light", "brightness: nothing is sent before somebody asks, then the panel gets it", "raw non-linear 511 360 awake -1 0",
        *(f"awake {level(n)} {i + 1}" for i, n in enumerate((0, 255, 360, 511))), 0)
    ran("dimmed", "240 pictures, and 40 changes of brightness as fast as they go", 240, 50, 60.5, 45)
    check(got.get("dimmed", [])[1:] == [f"awake {level(400)} 44", "0", "0 0"], "all of them arrived, and between two pictures", got.get("dimmed"))
    was("off", "off: the picture is black, then the panel is sent to sleep, and a change of brightness waits", "off", "09600438 02002000",
        "0x00000000 0x00000000 0x00000000", 0, "asleep -1 44")
    check(got.get("on", [])[:1] == ["on"] and "off: 0;on: 0;30 pictures" in got["on"][1] and got["on"][2:] == ["0", "0", f"awake {level(100)} 45"],
          "on again with all its settings and that brightness, and it goes on", got.get("on"))
    check("off: 0;on: 0;" * 6 + "5 pictures" in got.get("again", [""])[0] and got["again"][1] in ("1", "2", "3", "4") and got["again"][2].startswith("awake 82 ") and
          got["again"][3:] == ["0 0 0", "0"], f"six times in a row, also at the moment when it falls asleep ({got.get('again', [0, '?'])[1]} times)", got.get("again"))
    check(got.get("no_sleep", [""])[0] == "off" and got["no_sleep"][1].startswith("awake 82 ") and got["no_sleep"][2] == "0", "sleep=0: only off", got.get("no_sleep"))
    check("5 pictures" in got.get("mute", [""])[0] and got["mute"][1].startswith(f"awake {level(100)} ") and got["mute"][2:4] == ["1 0", "Y 0"] and
          "does not call after its sleep" in got["mute"][4], "it does not call when it is woken: it is woken again", got.get("mute"))
    check("5 pictures" in got.get("very_mute", [""])[0] and got["very_mute"][1].startswith(f"awake {level(100)} ") and got["very_mute"][2:4] == ["5 0", "N 0"] and
          "no more of that" in got["very_mute"][4], "nor four times more: the next picture wakes it, and it is not sent to sleep any more", got.get("very_mute"))
    check("5 pictures" in got.get("no_more", [""])[0] and got["no_more"][1].startswith("awake") and got["no_more"][2:] == ["5", "on"], "but still off and on", got.get("no_more"))
    # twice for off and on, twice more when the program ends and the kernel's text comes back
    check("off: 0;on: 0;5 pictures" in got.get("deaf", [""])[0] and got["deaf"][1:3] == ["4", "0"] and "could not be told to switch on" in got["deaf"][3],
          "a panel that takes no commands: it says so, and pictures go on", got.get("deaf"))
    was("no_commands", "commands=0: only black", "on", "0x00000000", 4)
    check("10 pictures" in got.get("silent", [""])[0] and int(got["silent"][1]) >= 10, "a panel that does not call: nobody waits for ever", got.get("silent"))
    ran("calls_again", "when it calls again all is well", 60, 55, 60.5, 4)
    check(got.get("calls_again", [])[1:] == ["0", "0"], "without one lost", got.get("calls_again"))
    check(got.get("gpu_look", [])[:1] == ["0"] and "dry: GPU_ID 0xffffffff" in got["gpu_look"][1], "the graphics chip's driver: only looks if not told otherwise",
          got.get("gpu_look"))
    check(got.get("gpu_unknown", [])[:1] == ["0"] and "not found" in got["gpu_unknown"][1], "does not start with a chip it does not know", got.get("gpu_unknown"))
    was("gpu_gone", "and can be unloaded", 0, 0)
    check(got.get("end", [])[:2] == ["0", "0"], "no access that was wrong", got.get("end"))
    png(text, out / "graphics-text.png", graphics.LINE) if text else None
    lit = sum(1 for i in range(0, len(text), 4 * 97) if text[i:i + 3] != b"\0\0\0")
    check(lit > 200, "at the end the kernel's text is back on it", f"{lit} lit points")
print("EMULATOR_FAILED" if check.failed else "EMULATOR_OK")
sys.exit(check.failed)
