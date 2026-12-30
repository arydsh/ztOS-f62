#!/usr/bin/env python3
"""Start the finished ztOS on an emulated F62.

  test-system.py --base ~/ztos-f62 --port <this port> --out <folder> all      the whole test, about 3 minutes
  test-system.py ... radio                   Wi-Fi and Bluetooth, which the other tests leave off: with a
                                             pretended chip, and with one that does not answer. Four minutes
  test-system.py ... check-script            a phone without ztOS: does scripts/ztos-check.sh work, and is
                                             the storage the same afterwards? About a minute
  test-system.py ... trial                   on-phone-speed.py, before it runs on the phone: does it get
                                             through, and stop when it has to? About four minutes
  test-system.py ... trial-battery           the same for on-phone-battery.sh, three minutes
  test-system.py ... trial-graphics          and for on-phone-graphics.sh, two
  test-system.py ... trial-both              the drivers of the graphics chip and of the screen together, as
                                             they are on the phone in the end: two minutes

or by hand:
  test-system.py --base ~/ztos-f62 --port <this port> --out <folder> disk     lay out the storage, ztOS on userdata
  test-system.py ... start [cold] [hung] [radio | silent]
                                             start the phone on that storage; cold: it was really switched
                                             off before, and there is no cable; hung: it has a graphics
                                             chip, and that hangs; radio: it has a chip for Wi-Fi and Bluetooth;
                                             silent: that does not answer
  test-system.py ... cable <in | out>        plug it into a computer, or unplug it
  test-system.py ... battery <name=value>... change something about its battery, see battery-chip.c
  test-system.py ... sh [--seconds N] <cmd>  run something in it as root
  test-system.py ... graphics <word>...      what /etc/ztos/f62-graphics says at the next start
  test-system.py ... shot <name.png>         a picture of its screen
  test-system.py ... tap <x> <y>             touch it there; swipe <x> <y> <x> <y>
  test-system.py ... key <power | volumeup | volumedown> [seconds]
  test-system.py ... off [--seconds N]       wait until it has restarted or switched itself off; it stays
                                             frozen at that point, with its last screen, until "stop"
  test-system.py ... log                     the kernel's last lines, as recovery finds them after a restart
  test-system.py ... stop                    pull the plug
  test-system.py ... check                   what changed on the storage, and is the file system whole?

As in run-emulator.py the board is QEMU's "virt", with the F62's own device tree on
top: its memory, its screen, its touchscreen (touch-chip.c), eight processor cores.
The startup files are those of the boot image. The storage is an emulated UFS chip with
the F62's 33 partitions and four other disks.

Nine things are not the F62's:
  the kernel     the image's settings plus drivers for the emulated chip's PCI port
                 (test-storage.py --build makes it)
  the registers  the clocks zufs and ztouch check read as they do on the phone, all
                 others as ones; what is written there is lost
  USB            its controller is a pretended one, with the other end of the cable in
                 the same machine; without the cable, the port there has no power
  the power firmware, which sets the processor's speed, and the power chip behind it with the
                 clock and the vibration motor: power-firmware.c answers for both, and every
                 message to it is looked at. QEMU's processor always runs alike.
  the battery    and its charger chip (battery-chip.c), which looks at every write to it
  the display    display-chip.c is compiled into the driver and looks at every access. The
                 screenshots are from where it says that the picture is
  the graphics chip: there is none, or one that hangs (gpu-chip.c). The processor draws
  the radio chip there is none either, or radio_chip.py's
  a root shell   on a serial port, for "sh". It comes with the startup files, by way of
                 /run; the system image has nothing of it.

Everything is about ten times slower than on the phone.
"""
import argparse
import hashlib
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import time
import zlib
from pathlib import Path

ap = argparse.ArgumentParser()
for a in ("base", "port", "out"):
    ap.add_argument(f"--{a}", required=True, type=Path)
ap.add_argument("--image", type=Path, help="the system image, if not the last one built")
ap.add_argument("--seconds", type=float, default=60)
ap.add_argument("what", choices="all radio check-script trial trial-battery trial-graphics trial-both disk start cable battery graphics sh shot tap swipe key off log stop check".split())
ap.add_argument("args", nargs="*")
args = ap.parse_args()
base, port, out = args.base.resolve(), args.port.resolve(), args.out.resolve()
out.mkdir(parents=True, exist_ok=True)
sys.dont_write_bytecode = True
sys.path.insert(0, str(port / "tests"))
import graphics_chip as graphics  # noqa: E402
import power_firmware as firmware  # noqa: E402
import radio_chip  # noqa: E402
IMAGE = args.image or base / "build/ztos/src/build/ztos/f62/root.img"
EMU = base / "build/storage/emulator-kernels"
WORK = base / "build/ztos-boot"
QEMU = base / "qemu/root/usr"
LU0, STATE = out / "lu0.img", out / "disk.json"
SCREEN, WIDTH, HEIGHT = 0xCA000000, 1080, 2400
# out of the way of the 256 MB below 0xbaa00000 that Linux sets aside for pictures, as on the phone
KERNEL, INITRD, DTB, STUB = 0x90000000, 0xA0000000, 0xA8000000, 0xA8800000
UART, PCI_ECAM = 0x9000000, 0x4010000000	# where QEMU has them
# sizes in KB of sda1 to sda33 of an SM-E625F with 128 GB, and of its disk
SIZES = """20480 20480 8192 8192 30720 512 4096 2048 4096 8192 64 60416 69436 71680 5120 1024 512 1024 16384 16384 16384 64 64
32768 4 9523200 409600 20480 614400 51200 51200 32768 113831936""".split()
DISK = 124944384
NAMES = {3: "efs", 12: "boot", 13: "recovery", 24: "metadata", 26: "super", 29: "cache", 33: "userdata"}	# as on the phone


def die(*what):
    sys.exit("test-system: " + " ".join(map(str, what)))


def run(*cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **kw)
    if r.returncode:
        die(" ".join(map(str, cmd))[:200], "\n" + r.stdout[-3000:])
    return r.stdout


def data(f, start, end):
    """the parts of a sparse file that are really there"""
    at = start
    while at < end:
        try:
            a = os.lseek(f, at, os.SEEK_DATA)
        except OSError:
            return
        if a >= end:
            return
        at = min(os.lseek(f, a, os.SEEK_HOLE), end)
        yield a, at


def outside(f, first, last, size):
    """SHA-256 of all blocks outside userdata that are not empty, however the file has its holes"""
    h = hashlib.sha256()
    for a, b in ((0, first), (last, size)):
        for x, y in data(f, a, b):
            while x < y:
                d = os.pread(f, min(1 << 20, y - x), x)
                for i in range(0, len(d), 4096):
                    if d[i:i + 4096].strip(b"\0"):
                        h.update(struct.pack("<Q", x + i) + d[i:i + 4096])
                x += len(d)
    return h.hexdigest()


def make_disk(system=True, radio=True):
    if (out / "qemu.pid").exists():
        die("the phone is running")
    LU0.unlink(missing_ok=True)
    with open(LU0, "wb") as f:
        f.truncate(DISK * 1024)
    table, at, places = "label: gpt\nfirst-lba: 6\n", 256, {}
    for i, kb in enumerate(map(int, SIZES), 1):
        name = NAMES.get(i, f"part{i}")
        table += f"start={at}, size={kb // 4}, name={name}\n"
        places[name] = (at * 4096, kb * 1024)
        at += kb // 4
    run("sfdisk", "-q", "--sector-size", "4096", LU0, input=table)
    for i, mb in ((1, 4), (2, 4), (3, 8), (4, 8)):
        (out / f"lu{i}.img").write_bytes(hashlib.shake_256(b"disk %d" % i).digest(mb << 20))
    first, size = places["userdata"]
    dst = os.open(LU0, os.O_RDWR)
    for name, (a, n) in places.items():	# something to lose in each of the others
        if name != "userdata":
            os.pwrite(dst, hashlib.shake_256(name.encode()).digest(min(n, 256 << 10)), a)
    n = 0
    if system:
        src = os.open(IMAGE, os.O_RDONLY)
        for a, b in data(src, 0, os.fstat(src).st_size):
            while a < b:
                c = os.copy_file_range(src, dst, min(b - a, 256 << 20), a, first + a)
                a, n = a + c, n + c
    else:	# what Android leaves there is as good as noise
        for a in (first, first + size // 2 - (1 << 20)):
            os.pwrite(dst, os.urandom(2 << 20), a)
    state = {"system": system, "first": first, "size": size, "outside": outside(dst, first, first + size, DISK * 1024),
             "all": None if system else outside(dst, 0, 0, DISK * 1024),
             "disks": [hashlib.sha256((out / f"lu{i}.img").read_bytes()).hexdigest() for i in range(1, 5)]}
    STATE.write_text(json.dumps(state))
    for name in ("wifi", "bluetooth") if system and not radio else ():	# to see that there is no chip takes a minute
        on_disk(f"/etc/ztos/f62-{name}", "off\n")
    print(f"userdata: {size >> 30} GB from byte {first}, {n >> 20} MB of them ztOS")


def device_tree(hung, radio):
    """the image's, with QEMU's interrupt controller, serial port and PCI added"""
    d = out / "phone.dtb"
    shutil.copy(WORK / "linux-7.3.7/out-f62/arch/arm64/boot/dts/exynos/exynos9825-f62-ztos.dtb", d)
    gic = "/soc@0/interrupt-controller@10101000"
    put = lambda *a: subprocess.run(["fdtput", *a[:-1], *a[-1].split("|")], check=True, stderr=subprocess.DEVNULL)
    put("-t", "x", str(d), gic, "reg", "8000000|1000|8010000|2000|8030000|2000|8040000|2000")
    put("-t", "s", str(d), "/psci", "method", "hvc")
    put("-d", str(d), "/timer", "clock-frequency")
    put("-t", "x", str(d), "/cpus/cpu@100", "reg", "6")
    put("-t", "x", str(d), "/cpus/cpu@101", "reg", "7")
    firmware.move(d)
    if hung:
        graphics.move(d)
    if radio:	# not at the phone's own serial port then
        put("-t", "s", str(d), "/soc@0/usi@108400c0", "status", "disabled")
    get = lambda *a: subprocess.run(["fdtget", *a], capture_output=True, text=True).stdout.split()
    parent = get("-t", "x", str(d), gic, "phandle")[0]
    cells = int((get(str(d), gic, "#address-cells") or ["0"])[0])
    if get(str(d), "/", "#address-cells") + get(str(d), "/", "#size-cells") != ["2", "1"]:
        die("the device tree's root has other cells than expected")
    cmdline = re.search(r'^CONFIG_CMDLINE="(.*)"$', (port / "kernel/f62_ztos.config").read_text(), re.M)[1]
    lines = "".join(f"<{slot << 11:#x} 0 0 {pin + 1} 0x{parent} {'0 ' * cells}0 {3 + (pin + slot) % 4} 4>, " for slot in range(4) for pin in range(4))
    dts = run("dtc", "-q", "-I", "dtb", "-O", "dts", d)
    dts += f"""
/ {{
	chosen {{
		bootargs = "{cmdline}";
		linux,initrd-start = <0 {INITRD:#x}>;
		linux,initrd-end = <0 {INITRD + (out / 'initrd').stat().st_size:#x}>;
	}};
	emulator_clock: clock-emulator {{
		compatible = "fixed-clock";
		#clock-cells = <0>;
		clock-frequency = <24000000>;
	}};
	pl011@9000000 {{
		compatible = "arm,pl011", "arm,primecell";
		reg = <0 {UART:#x} 0x1000>;
		interrupt-parent = <0x{parent}>;
		interrupts = <0 1 4>;
		clocks = <&emulator_clock>, <&emulator_clock>;
		clock-names = "uartclk", "apb_pclk";
	}};
	pcie@4010000000 {{
		compatible = "pci-host-ecam-generic";
		device_type = "pci";
		reg = <{PCI_ECAM >> 32:#x} {PCI_ECAM & 0xffffffff:#x} 0x10000000>;
		bus-range = <0 0xff>;
		#address-cells = <3>;
		#size-cells = <2>;
		/* only its upper part: below, the F62 has its registers */
		ranges = <0x2000000 0 0x30000000 0 0x30000000 0 0xef00000>;
		#interrupt-cells = <1>;
		interrupt-map-mask = <0x1800 0 0 7>;
		interrupt-map = {lines.rstrip(', ')};
		dma-coherent;
	}};
}};
"""
    (out / "phone.dts").write_text(radio_chip.describe(dts, parent) if radio else dts)
    run("dtc", "-q", "-I", "dts", "-O", "dtb", "-o", d, out / "phone.dts")


# the switch of each port at the other end of the cable
PORTS = "/sys/bus/usb/devices/*/usb*-port*/disable"


def startup_files(cold, hung, radio):
    """those of the boot image, with stand-ins where they would ask the F62's hardware"""
    d = out / "startup"
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir()
    built = EMU / "out-window"
    chip = d / "chip"
    chip.mkdir()
    for c in ("touch-chip.c", "battery-chip.c"):
        shutil.copy(port / "tests" / c, chip)
    (chip / "Makefile").write_text("obj-m := i2c-exynos5.o\ni2c-exynos5-y := touch-chip.o battery-chip.o\n")
    speed, battery, clock, link = d / "speed", d / "battery", d / "clock", d / "link"
    shutil.copytree(port / "kernel/cpufreq", speed)
    shutil.copytree(port / "kernel/battery", battery)
    shutil.copytree(port / "kernel/powerchip", clock)
    link.mkdir()
    for f in ("Kbuild", "pcie-exynos9820.c"):
        shutil.copy(WORK / "module-pcie-exynos9820" / f, link)
    for m in (chip, speed, battery, clock, *([] if radio else [link])):
        run("make", "-C", base / "build/linux-7.3.7", f"O={built}", "ARCH=arm64", "CROSS_COMPILE=aarch64-linux-gnu-", f"M={m}", "modules",
            env=dict(os.environ, LC_ALL="C"))
    # QEMU's storage, but with what lets the link sleep in the phone's driver
    storage, mine = d / "storage", (WORK / "module-ufs-exynos9820/exynos9820-ufs.c").read_text()
    storage.mkdir()
    linux = (base / "build/linux-7.3.7/drivers/ufs/host/ufshcd-pci.c").read_text()
    hooks = "static struct ufs_hba_variant_ops ufs_qemu_hba_vops = {\n"
    pieces = [re.search(p, mine, re.S)[0] for p in (r"static bool ufs_clk_gating;.*?(?=/\* Samsung's probe)", r"static unsigned int ufs_sleeps;.*?\n\n")]
    if linux.count(hooks) != 1:
        die("Linux's ufshcd-pci.c has changed")
    (storage / "ufs-exynos9820.c").write_text(linux.replace(hooks, "".join(pieces) + '#include "storage-chip.c"\n' + hooks + "\tCHIP_HOOKS,\n"))
    shutil.copy(port / "tests/storage-chip.c", storage)
    (storage / "Makefile").write_text("obj-m := ufs-exynos9820.o\n")
    run("make", "-C", base / "build/linux-7.3.7", f"O={built}", "ARCH=arm64", "CROSS_COMPILE=aarch64-linux-gnu-", f"M={storage}", "modules",
        env=dict(os.environ, LC_ALL="C"))
    graphics.display(built, d / "display")
    graphics.resting(built, d / "rest")
    firmware.build(d / "power-firmware")
    brcm = "drivers/net/wireless/broadcom/brcm80211"
    drivers = {"phy-exynos5-usbdrd.ko": "drivers/phy/samsung", "dwc3.ko": "drivers/usb/dwc3", "dwc3-exynos.ko": "drivers/usb/dwc3",
               "exynos-mailbox.ko": "drivers/mailbox", "acpm-protocol.ko": "drivers/firmware/samsung", "gpu-sched.ko": "drivers/gpu/drm/scheduler",
               "panfrost.ko": "drivers/gpu/drm/panfrost", "drm_dma_helper.ko": "drivers/gpu/drm", "cfg80211.ko": "net/wireless",
               "brcmutil.ko": f"{brcm}/brcmutil", "brcmfmac.ko": f"{brcm}/brcmfmac", "brcmfmac-wcc.ko": f"{brcm}/brcmfmac/wcc",
               "exynos-usi.ko": "drivers/soc/samsung", "samsung_tty.ko": "drivers/tty/serial", "bluetooth.ko": "net/bluetooth",
               "rfcomm.ko": "net/bluetooth/rfcomm", "bnep.ko": "net/bluetooth/bnep", "btbcm.ko": "drivers/bluetooth", "hci_uart.ko": "drivers/bluetooth"}
    modules = {"ufs-exynos9820.ko": storage / "ufs-exynos9820.ko", "i2c-exynos5.ko": chip / "i2c-exynos5.ko", "f62_cpufreq.ko": speed / "f62_cpufreq.ko",
               "f62_memory.ko": speed / "f62_memory.ko", "f62_rest.ko": d / "rest/f62_rest.ko", "f62_battery.ko": battery / "f62_battery.ko", "f62_powerchip.ko": clock / "f62_powerchip.ko",
               "f62_display.ko": d / "display/f62_display.ko", **{m: built / folder / m for m, folder in drivers.items()},
               "pcie-exynos9820.ko": link / "pcie-exynos9820.ko"}
    if radio:	# the simulated ones need this, where the phone's driver has a part of its own
        modules |= {"pcie-exynos9820.ko": radio_chip.wifi(built, d / "radio"), "brcmfmac-wcc.ko": built / "net/mac80211/mac80211.ko"}
    devmem = re.search(r"^devmem\(\) \{.*?^\}\n", (port / "tests/storage-init.sh").read_text(), re.S | re.M)[0]
    power = (port / "tests/fake-power.sh").read_text()
    # touch-scenario.sh knows the clocks' registers as S-Boot leaves them; two more are left on by its trials
    clocks = re.search(r"^fake_start\n.*?(?=^#)", (port / "tests/touch-scenario.sh").read_text(), re.S | re.M)[0]
    clocks += "reg 0x1a2420bc 0\nreg 0x104020a0 0x200000\n"
    # should the phone still be in the startup files after a minute, its log says what it waits for
    before = "(sleep 60; echo w > /proc/sysrq-trigger) 2> /dev/null &\n/power-firmware &\n"
    if cold:
        # What the power chip comes up with, as seen on the phone (0x59 = 0x3c). Android sets
        # Samsung's 48, and that stays through every restart.
        clocks += "echo 60 > $SIM/chip.89\n"
        before += f"for p in {PORTS}; do echo 1 > $p; done\n"
    shell = """
# --- added by test-system.py: a root shell for the test, on a serial port
mkdir -p /run/systemd/system/sysinit.target.wants
cat > /run/systemd/system/test-shell.service <<-'EOS'
	[Unit]
	DefaultDependencies=no
	IgnoreOnIsolate=yes
	[Service]
	ExecStart=/bin/bash --norc --noediting
	Environment=PS1= PS2= HOME=/root TERM=dumb
	StandardInput=tty-force
	StandardOutput=tty
	StandardError=tty
	TTYPath=/dev/ttyAMA0
	Restart=always
	RestartSec=0
	OOMScoreAdjust=-1000
EOS
ln -s ../test-shell.service /run/systemd/system/sysinit.target.wants/
"""
    if radio:	# switched off, until its driver finds it again
        shell += "echo 1 > /sys/bus/pci/devices/0000:01:00.0/remove\n"
    change = {
        "/bin/zufs": lambda t: t.replace("\n", "\n" + devmem, 1),
        "/bin/zpower": lambda t: t.replace("\n", "\n" + power, 1),
        "/bin/ztouch": lambda t: t.replace("\n", "\n" + power, 1),
        # on the phone muic() in pre-usb.sh loads this driver; here it finds no USB switch
        "/etc/zboot/pre-usb": lambda t: before + t + f"\n(\n{power}\n{clocks}\ninsmod /lib/modules/zboot/i2c-exynos5.ko cable={int(not cold)}\n)\n",
        "/etc/zboot/pre-switch": lambda t: t + shell}
    lines = [f"file /power-firmware {d}/power-firmware 0755 0 0"]
    if hung:
        graphics.program("gpu-chip", d / "gpu-chip")
        lines.append(f"file /gpu-chip {d}/gpu-chip 0755 0 0")
        before += "/gpu-chip &\n"
    if not json.loads(STATE.read_text())["system"]:	# then the shell is wanted in the startup files' own rescue mode
        change["/etc/zboot/pre-switch"] = lambda t: t
        usual = change["/etc/zboot/pre-usb"]
        change["/etc/zboot/pre-usb"] = lambda t: usual(t) + """
(while [ ! -e /run/zboot.hold ]; do sleep 1; done; while :; do setsid sh -c 'exec sh -i < /dev/ttyAMA0 > /dev/ttyAMA0 2>&1'; sleep 1; done) &
"""
        shutil.copy(port / "scripts/ztos-check.sh", d / "ztos-check.sh")
        lines.append(f"file /ztos-check.sh {d}/ztos-check.sh 0755 0 0")
    if args.what == "trial":
        shutil.copy(port / "tests/on-phone-speed.py", d / "on-phone-speed.py")
        run("aarch64-linux-gnu-gcc", "-static", "-s", "-O2", "-ftree-vectorize", "-Wall", "-Wextra", "-Werror", "-o", d / "speed-probe",
            port / "tests/speed-probe.c", "-lm", "-lpthread")
        lines += ["dir /trial 0755 0 0"] + [f"file /trial/{f} {d}/{f} 0755 0 0" for f in ("on-phone-speed.py", "speed-probe")]
        shell += "cp -r /trial /run/\n"
    if args.what == "trial-battery":
        for f in (port / "tests/on-phone-battery.sh", battery / "f62_battery.ko"):
            shutil.copy(f, d)
        lines += ["dir /trial 0755 0 0"] + [f"file /trial/{f} {d}/{f} 0644 0 0" for f in ("on-phone-battery.sh", "f62_battery.ko")]
        shell += "cp -r /trial /run/\n"
    if args.what in ("trial-graphics", "trial-both"):
        shutil.copy(port / "tests/on-phone-graphics.sh", d)
        shutil.copy(IMAGE.parent / "root/usr/local/lib/zboot/gpu-test", d)
        graphics.program("page-test", d / "page-test")
        lines += ["dir /trial 0755 0 0"] + [f"file /trial/{f} {d}/{f} 0755 0 0" for f in ("on-phone-graphics.sh", "gpu-test", "page-test", "gpu-chip")]
        shell += "cp -r /trial /run/\n"
    for line in (WORK / "initramfs/list").read_text().splitlines():
        w = line.split()
        if w[0] == "file":
            name = w[1].rsplit("/", 1)[-1]
            if name in modules:
                w[2] = str(modules.pop(name))
            elif w[1] in change:
                new = d / name
                new.write_text(change.pop(w[1])(Path(w[2]).read_text()))
                w[2] = str(new)
        lines.append(" ".join(w))
    if modules or change:
        die("not among the startup files:", [*modules, *change])
    (d / "list").write_text("\n".join(lines) + "\n")
    (out / "initrd").write_bytes(subprocess.run([EMU / "gen_init_cpio", d / "list"], check=True, stdout=subprocess.PIPE).stdout)


def start(cold=False, hung=False, radio=False, silent=False):
    if (out / "qemu.pid").exists():
        die("already running (or stop it first)")
    if not STATE.exists():
        die("no storage yet: disk")
    (out / "picture").unlink(missing_ok=True)
    startup_files(cold, hung, radio)
    device_tree(hung, radio or silent)
    (out / "stub.S").write_text(f"ldr x0, ={DTB:#x}\nmov x1, xzr\nmov x2, xzr\nmov x3, xzr\nldr x4, ={KERNEL:#x}\nbr x4\n")
    run("aarch64-linux-gnu-gcc", "-c", "-o", out / "stub.o", out / "stub.S")
    run("aarch64-linux-gnu-objcopy", "-O", "binary", "-j", ".text", out / "stub.o", out / "stub.bin")
    for s in ("qmp", "shell", "radio"):
        (out / s).unlink(missing_ok=True)
    load = lambda f, addr: ["-device", f"loader,file={f},addr={addr:#x},force-raw=on"]
    cmd = [QEMU / "bin/qemu-system-aarch64", "-L", QEMU / "share/qemu", "-object", "memory-backend-ram,id=ram,size=40G,reserve=off",
           "-M", "virt,gic-version=2,memory-backend=ram", "-smp", "8", "-m", "40G", "-cpu", "cortex-a55", "-accel", "tcg,thread=multi",
           "-nodefaults", "-display", "none", "-action", "reboot=shutdown,shutdown=pause",
           *load(EMU / "window/Image", KERNEL), *load(out / "initrd", INITRD), *load(out / "phone.dtb", DTB), *load(out / "stub.bin", STUB),
           "-device", f"loader,addr={STUB:#x},cpu-num=0",
           "-chardev", f"socket,id=shell,path={out}/shell,server=on,wait=off", "-serial", "chardev:shell",
           "-qmp", f"unix:{out}/qmp,server=on,wait=off", "-device", "ufs,serial=test,id=chip"]
    for i in range(5):
        cmd += ["-drive", f"file={out}/lu{i}.img,format=raw,if=none,id=lu{i},cache=unsafe", "-device", f"ufs-lu,drive=lu{i},lun={i}"]
    if radio or silent:
        cmd += ["-chardev", f"socket,id=radio,path={out}/radio,server=on,wait=off", "-serial", "chardev:radio"]
    if radio:
        cmd += ["-device", "pcie-root-port,id=radioport,chassis=1", "-device", "pci-testdev,bus=radioport"]
    p = subprocess.Popen([str(c) for c in cmd], stdin=subprocess.DEVNULL, stdout=open(out / "qemu.txt", "w"), stderr=subprocess.STDOUT,
                         start_new_session=True, env=dict(os.environ, LD_LIBRARY_PATH=str(QEMU / "lib/x86_64-linux-gnu")))
    time.sleep(1)
    if p.poll() is not None:
        die("QEMU stopped:", (out / "qemu.txt").read_text())
    if radio:	# ends together with the phone
        subprocess.Popen([sys.executable, "-I", port / "tests/radio_chip.py", out / "radio", out / "radio.txt"], stdin=subprocess.DEVNULL,
                         stdout=open(out / "radio-chip.txt", "w"), stderr=subprocess.STDOUT, start_new_session=True)
    (out / "qemu.pid").write_text(f"{p.pid}\n")
    (out / "started").write_text(f"{time.time()}\n")
    print(f"running, process {p.pid}")


def alive():
    f = out / "qemu.pid"
    if not f.exists():
        return 0
    pid = int(f.read_text())
    try:
        if "qemu-system" in Path(f"/proc/{pid}/cmdline").read_text().split("\0")[0] and Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] != "Z":
            return pid
    except OSError:
        pass
    f.unlink()
    return 0


def qmp(*commands):
    """send commands to QEMU; the last one's answer"""
    s = socket.socket(socket.AF_UNIX)
    s.connect(str(out / "qmp"))
    f = s.makefile("rw")
    f.readline()
    for name, a in (("qmp_capabilities", {}), *commands):
        f.write(json.dumps({"execute": name, "arguments": a}) + "\n")
        f.flush()
        while True:
            r = json.loads(f.readline())
            if "error" in r:
                die("QEMU:", r["error"])
            if "return" in r:
                break
    return r["return"]


def shell(command, seconds):
    """run a command in the phone; what it printed, and its exit code or None"""
    s = socket.socket(socket.AF_UNIX)
    s.connect(str(out / "shell"))
    mark = f"END-{os.getpid()}-{time.time_ns()}"
    # echo is off for the command itself; the mark is put together only by the shell
    s.sendall(f"\nstty -echo -onlcr 2>/dev/null; printf '\\n%s\\n' BEGIN'-{mark}'\n{command}\nprintf '\\n%s %s\\n' {mark[:4]}'{mark[4:]}' $?\n".encode())
    got, end = b"", time.time() + seconds
    while time.time() < end:
        s.settimeout(max(0.1, end - time.time()))
        try:
            d = s.recv(65536)
        except TimeoutError:
            break
        if not d:
            break
        got += d
        text = got.decode("utf-8", "replace").replace("\r", "")
        m = re.search(rf"\nBEGIN-{mark}\n(.*?)\n{mark} (\d+)\n", text, re.S)
        if m:
            return m[1].strip("\n"), int(m[2])
    text = got.decode("utf-8", "replace").replace("\r", "")
    return text.split(f"\nBEGIN-{mark}\n")[-1], None


def shown():
    """where the picture on the screen is, how long its lines are, and whether the panel is on"""
    last, words = out / "picture", []
    if qmp(("query-status", {}))["status"] == "running":
        words = shell("cat /sys/module/f62_display/parameters/is", 5)[0].split()
        if len(words) == 5:
            last.write_text(" ".join(words))
    if len(words) != 5 and last.exists():	# frozen or too busy: as it was the last time
        words = last.read_text().split()
    return (int(words[0], 16), (int(words[1], 16) & 0xFFFF) * 4, words[4] == "on") if len(words) == 5 else (SCREEN, WIDTH * 4, True)


def shot(name):
    raw = out / "screen.bin"
    at, line, lit = shown()
    qmp(("pmemsave", {"val": at, "size": line * HEIGHT, "filename": str(raw)}))
    d = raw.read_bytes()
    raw.unlink()
    d = b"".join(d[y * line:][:WIDTH * 4] for y in range(HEIGHT)) if lit else bytes(WIDTH * HEIGHT * 4)
    rgb = bytearray(3 * WIDTH * HEIGHT)
    rgb[0::3], rgb[1::3], rgb[2::3] = d[2::4], d[1::4], d[0::4]
    rows = b"".join(b"\0" + rgb[y * 3 * WIDTH:(y + 1) * 3 * WIDTH] for y in range(HEIGHT))
    chunk = lambda t, c: struct.pack(">I", len(c)) + t + c + struct.pack(">I", zlib.crc32(t + c))
    (out / name).write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", WIDTH, HEIGHT, 8, 2, 0, 0, 0)) +
                             chunk(b"IDAT", zlib.compress(rows, 6)) + chunk(b"IEND", b""))
    colours = len({d[i:i + 3] for i in range(0, len(d), 4 * 211)})
    print(f"{out / name}: {colours} colours, {time.time() - float((out / 'started').read_text()):.0f} s after the start")


def key(name, held=0.0):
    """press a button: what is written to an input device's node counts as coming from it"""
    code = {"power": 116, "volumeup": 115, "volumedown": 114}[name]
    event = lambda *v: "".join(f"\\x{b:02x}" for b in struct.pack("<qqHHi", 0, 0, *v) + struct.pack("<qqHHi", 0, 0, 0, 0, 0))
    text, code = shell(f"""n=$(grep -lx gpio-keys /sys/class/input/event*/device/name) && n=${{n%/device/name}} && n=/dev/input/${{n##*/}} &&
printf '{event(1, code, 1)}{"' > $n && sleep %s && printf '" % held if held else ""}{event(1, code, 0)}' > $n""", held + 20)
    if code:
        die("the button did not get through:", text)


def touch(*points, steps=12, pause=0.03):
    """one finger along these points of the screen, by way of the touchscreen's own coordinates"""
    at = lambda x, y: f"{round(x * 4096 / WIDTH)} {round(y * 4096 / HEIGHT)}"
    to = "/sys/module/i2c_exynos5/parameters/touch"
    lines = [f"echo 0 1 {at(*points[0])} > {to}"]
    for (x, y), (u, v) in zip(points, points[1:]):
        lines += [f"sleep {pause}; echo 0 2 {at(x + (u - x) * i / steps, y + (v - y) * i / steps)} > {to}" for i in range(1, steps + 1)]
    # a tap is short: this phone is so slow that ztOS would take a longer one for a long press
    text, code = shell("\n".join([*lines, "sleep 0.05" if len(points) > 1 else "", f"echo 0 3 {at(*points[-1])} > {to}"]), 30)
    if code:
        die("the touch did not get through:", text)


def cable(there):
    text, code = shell(f"for p in {PORTS}; do echo {int(not there)} > $p || exit 1; done", 20)
    if code:
        die("the cable:", text)
    battery(f"cable={int(there)}")


def battery(*change):
    """the world of battery-chip.c: name=value"""
    text, code = shell("cd /sys/module/i2c_exynos5/parameters && " + " && ".join(f"echo {c.split('=')[1]} > {c.split('=')[0]}" for c in change), 10)
    if code:
        die("the battery:", text)


def on_disk(path, text=None, link=False):
    """a file of the system on the storage, while the phone is off: this text, or none; or a link to that"""
    place = f"{LU0}?offset={json.loads(STATE.read_text())['first']}"
    if "needs_recovery" in run("debugfs", "-R", "features", place):	# what is changed now would be mixed up with its journal
        die("the phone was not shut down properly: start it and do that, or make a new disk")
    run("debugfs", "-w", "-R", f"rm {path}", place)
    if link:
        run("debugfs", "-w", "-R", f"symlink {path} {text}", place)
    elif text is not None:
        (out / "file").write_text(text)
        run("debugfs", "-w", "-R", f"write {out}/file {path}", place)


def check():
    if alive():
        die("still running")
    old = json.loads(STATE.read_text())
    first, last = old["first"], old["first"] + old["size"]
    f = os.open(LU0, os.O_RDONLY)
    ok = outside(f, first, last, DISK * 1024) == old["outside"]
    print("ok     nothing outside userdata has changed on its disk" if ok else "FAIL   something outside userdata has changed")
    disks = [hashlib.sha256((out / f"lu{i}.img").read_bytes()).hexdigest() for i in range(1, 5)] == old["disks"]
    print("ok     nor on the four other disks" if disks else "FAIL   another disk has changed")
    r = subprocess.run(["e2fsck", "-fn", f"{LU0}?offset={first}"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    print(("ok     " if r.returncode == 0 else "FAIL   ") + "ztOS's file system: " + r.stdout.strip().splitlines()[-1])
    if r.returncode:
        print(r.stdout[-1500:])
    if not (ok and disks and r.returncode == 0):
        sys.exit(1)
    print("DISK_OK")


def off(seconds):
    t = time.time()
    while qmp(("query-status", {}))["status"] == "running":
        if time.time() - t > seconds:
            die(f"still running after {seconds:.0f} s")
        time.sleep(0.2)
    return time.time() - t


def stop():
    pid = alive()
    if pid:
        os.kill(pid, signal.SIGTERM)
        while alive():
            time.sleep(0.1)
    return pid


# what is asked in the running system: one line each, "name: value"
ASK = """
say() { echo "$1: $(eval "$2" 2>&1 | tr '\\n' ' ' | sed 's/ *$//')"; }
say state 'systemctl is-system-running --wait'
say failed 'systemctl --failed --no-legend --plain'
say kernel '[ -e /usr/lib/modules/$(uname -r)/modules.builtin ] && echo known'
say cores 'cat /sys/devices/system/cpu/online'
say root 'findmnt -no SOURCE,FSTYPE / ; findmnt -no OPTIONS / | cut -d, -f1; df --output=size -BG / | tail -1'
say writable 'grep -l 0 /sys/class/block/sd*/ro | cut -d/ -f5'
say window 'cut -d" " -f1 /sys/module/ufshcd_core/parameters/write_window'
say guard 'systemctl is-active zboot-guards; cat /run/zguard/state'
say hold 'ls /run/zboot.hold'
say usb 'ip -br -4 addr show usb0 | tr -s " " | cut -d" " -f3'
say ssh 'exec 3<>/dev/tcp/172.16.42.1/22; read -t 9 -r -u 3 l; echo "$l" | cut -c1-15'
say cable 'cat /sys/class/udc/*/state'
say touch 'cat /sys/bus/i2c/devices/1-0048/input/input*/name'
say supplies 'cat /run/sim/chip.88 /run/sim/chip.89'
say brightness 'cat /sys/class/backlight/f62-panel/max_brightness; stat -c "%G %a" /sys/class/backlight/f62-panel/brightness; ls /run/ztos-panel-bl'
say clock 'cat /sys/class/rtc/rtc0/name; f62-clock'
say motor 'busctl get-property org.ztos.ial /org/ztos/ial/Haptics org.ztos.ial.Haptics1 Device; cat /sys/class/input/input*/name | grep vib'
say nokey 'ssh -n -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null root@172.16.42.1 id'
say foreign 'blockdev --setrw /dev/sda3; dd if=/dev/zero of=/dev/sda3 bs=4096 count=1 oflag=direct || echo refused'
say memory 'free -m | sed -n 2p | tr -s " " | cut -d" " -f2'
say most 'grep -v "^#" /etc/ztos/f62-speed'
say policies 'cd /sys/devices/system/cpu/cpufreq && ls -d policy*'
say governors 'cat /sys/devices/system/cpu/cpufreq/policy*/scaling_governor'
say driver 'cd /sys/module/f62_cpufreq/parameters && cat send stopped'
say slow 'f62-memory'
say rests 'f62-rest; cat /sys/module/f62_rest/parameters/bad'
say asked 'grep -v "^#" /etc/ztos/f62-battery | cut -d" " -f1'
say battery 'cd /sys/class/power_supply && cat max170xx_battery/{capacity,status} max77705-charger/online'
say chip 'cd /sys/module/i2c_exynos5/parameters && cat settings bad harm'
say zones 'cat /sys/class/thermal/thermal_zone*/type 2>/dev/null | grep -c max'
say drawing 'f62-graphics'
say doors 'ls /dev/dri'
"""


def asked():
    """what the power firmware was asked for, the speeds it left, whether it was always there; and the power chip behind it"""
    f = out / "firmware.bin"
    qmp(("pmemsave", {"val": firmware.BASE, "size": firmware.SIZE, "filename": str(f)}))
    d = f.read_bytes()
    f.unlink()
    return *firmware.judge(d), firmware.pause(d), firmware.chip(d)


def kept_log():
    """the end of the kernel's log, as recovery finds it after a restart"""
    qmp(("pmemsave", {"val": 0xEB308000, "size": 0x8000, "filename": str(out / "ramoops.bin")}))
    d = (out / "ramoops.bin").read_bytes()[0x4000:]	# a ring: signature, where it begins, how full it is
    at, n = struct.unpack_from("<II", d, 4)
    return (d[12 + at:12 + n] + d[12:12 + at]).decode("utf-8", "replace").splitlines()


# in the phone: the shell is there, and its log is not the one of the start before
LOG = "/home/ztos/.local/state/ztmetro.log"
UP = f"pgrep -x ztmetro > /dev/null && grep -q 'splash removed' {LOG}"
fails = []


def expect(name, ok, what):
    print(("ok     " if ok else "FAIL   ") + f"{name}: {what}", flush=True)
    if not ok:
        fails.append(name)


def answers():
    """wait for the system"""
    t = time.time()
    while True:	# the shell on the serial port is one of the first things there
        text, code = shell("echo here", 5)
        if code == 0:
            break
        if time.time() - t > 90:
            shot("stuck.png")
            print("\n".join(kept_log()))
            die("no answer from the system")


def logged(word, seconds=20):
    """wait until ztMETRO's log has it, since mark()"""
    there = f"tail -n +$((LINES_SEEN + 1)) {LOG} | grep -q '{word}'"
    return shell(f"for i in $(seq {seconds * 4}); do {there} && break; sleep 0.25; done; {there}", seconds + 10)[1] == 0


def mark():
    shell(f"LINES_SEEN=$(wc -l < {LOG})", 10)


def unlock():
    for i in range(3):	# it takes no touch while it is still busy with its start
        mark()
        touch((540, 2000), (540, 400))
        if logged("unlocked", 10):
            return True
    return False


def trial():
    stop()
    make_disk(radio=False)
    # a phone that has no speed control yet: with this file the drivers are loaded at each start
    on_disk("/etc/ztos/f62-speed")
    on_disk("/etc/ztos/f62-clock")
    on_disk("/etc/ztos/f62-graphics")
    start()
    answers()
    shell("systemctl is-system-running --wait", 120)
    # The phone's heat guard does not know the driver yet at that time. This one does, and would renew its own limit.
    shell("pkill -STOP -x zguard", 10)
    # and its screen is off, which after a few seconds leaves programs only two cores
    shell(f"for i in $(seq 90); do {UP} && break; sleep 1; done", 100)
    key("power")
    cores = "/sys/fs/cgroup/system.slice/cpuset.cpus"
    text = shell(f"for i in $(seq 60); do grep -qx 0-1 {cores} && break; sleep 1; done; grep screen= /run/zrnperfd.status; cat {cores}", 70)[0]
    expect("as on the phone", text == "screen=off\n0-1", f"the screen is off and programs have two cores: {text.split()}")
    boot = " ".join(map(str, firmware.BOOT))

    def do(what):
        return shell(f"PROBE_PLACE={firmware.BASE:#x} python3 -I /run/trial/on-phone-speed.py {what} 2>&1", 400)

    def mode(m):
        """how the power firmware behaves, see power-firmware.c"""
        return (f"python3 -c 'import mmap, os; mmap.mmap(os.open(\"/dev/mem\", os.O_RDWR | os.O_SYNC), 4096, "
                f"offset={firmware.BASE + 0x80000:#x})[0] = {m}'")

    t = time.time()
    for what, last in (("look", "SPEED_LOOK_OK"), ("try", "SPEED_TRIAL_OK")):
        text, code = do(what)
        print(text)
        expect(what, code == 0 and text.endswith(last), f"exit code {code}, {time.time() - t:.0f} s")
    count, bad, left, pause, _ = asked()
    expect("requests to the power firmware", count > 60 and not bad and all(a <= b for a, b in zip(left, firmware.BOOT)),
           f"{count}, {len(bad)} of them wrong; at the end it is at {left}, not above S-Boot's; {pause}")

    # and now with something wrong: what has to be done before and after, and the reason it should give
    guard = "/usr/local/lib/zboot/zguard"
    hot = f"""cat > /run/hot <<'E'
#!/bin/sh
n=$(($(cat /run/hot.n 2>/dev/null || echo 0) + 1)); echo $n > /run/hot.n
[ $n -lt 60 ] && echo "hottest 40 C" || echo "hottest 76 C"
E
chmod +x /run/hot; mount --bind /run/hot {guard}"""
    for name, before, after, why in (
            ("a firmware that says yes and does nothing", mode(2), mode(0), "asked for 949 MHz, the PLL is at 1053"),
            ("a core that calculates wrongly", "sed -i s/3c8ae/3c8af/ /run/trial/on-phone-speed.py", "sed -i s/3c8af/3c8ae/ /run/trial/on-phone-speed.py", "wrong results"),
            ("heat", hot, f"umount {guard}", r"76 C with the PLLs at \[\d+, \d+, 1378\]")):
        ready = [do("off")[1], shell("dmesg -C", 10)[1], do("look")[1], shell(before, 10)[1]]
        text, code = do("try")
        then = shell("cd /sys/module/f62_cpufreq/parameters; for i in 1 2 3 4 5; do cat limit_khz; sleep 1; done; systemctl show -p MainPID --value zrnperfd | xargs ps -o stat=", 20)[0].split("\n")
        ready.append(shell(after, 10)[1])
        reason = re.search("^STOP: .*", text, re.M)
        good = (ready == [0] * 5 and code == 1 and reason and re.search(why, reason[0]) and "SPEED_TRIAL_FAILED" in text and
                f"back to S-Boot's speeds: {boot}\n" in text and then[:5] == [boot] * 5 and then[5][0] in "SR")
        expect(name, good, f"{reason[0] if reason else text[-600:]}; back at S-Boot's speeds, and they stay the limit" + ("" if good else f" {ready} {code} {then}"))
    stop()
    print(f"{len(fails)} failed: {fails}" if fails else "TRIAL_OK")
    sys.exit(bool(fails))


def trial_battery():
    stop()
    make_disk(radio=False)
    # a phone that does not have the driver yet
    on_disk("/etc/ztos/f62-battery")
    on_disk("/etc/ztos/f62-graphics")
    start()
    answers()
    shell("systemctl is-system-running --wait", 120)

    def left():
        """how the chip is: mode, watchdog, mA, mV, mA from the cable; what the battery must not have got, twice; how often it was written to"""
        return shell("cat /sys/module/i2c_exynos5/parameters/{settings,bad,harm,writes} | xargs", 10)[0].split()

    def do(what, *world):
        if world:
            battery(*world)
        text, code = shell(f"EXTRA=cmgp=0x50200000 LONGEST=35 sh /run/trial/on-phone-battery.sh {what} 2>&1", 70)
        return text, code, left()

    s_boot = "5 1 450 4350 500 0 0 0".split()	# what S-Boot leaves
    text, code, chip = do("look", "level=640", "load=250", "wakes=1")	# the hardest way: see battery-chip.c
    print(text)
    expect("look", code == 0 and text.endswith("BATTERY_LOOK_OK") and chip == s_boot, f"exit code {code}, the chip is as S-Boot left it: {chip}")

    do("record 20", "cable=0")
    time.sleep(8)
    battery("cable=3")
    text, code = shell("for i in $(seq 40); do grep -q END /run/trial/battery.log && break; sleep 1; done; cat /run/trial/battery.log; ls /sys/class/power_supply", 50)
    print(text)
    lines = text.split("\n")
    expect("record", len(lines) == 5 and lines[-1] == "END" and "cable=0" in lines[0] and "cable=1" in lines[3] and "offer=1800" in lines[3] and left() == chip,
           "a line every 5 s, the charger is seen, the driver is gone at the end, nothing was written")

    battery("cable=1")
    text, code, chip = do("charge 12")
    print(text)
    expect("charge", code == 0 and text.endswith("BATTERY_CHARGE_OK") and chip[:7] == "4 0 550 4270 400 0 0".split(), f"exit code {code}, the chip is left at {chip}")

    text, code, chip = do("watchdog", "watchdog_ms=22000")
    print(text)
    expect("watchdog", code == 0 and text.endswith("BATTERY_WATCHDOG_OK") and chip[:7] == "4 0 500 4150 400 0 0".split(), f"exit code {code}, the chip is left at {chip}")

    # and with something wrong: does it say so, and is the charging off afterwards?
    for name, what, before, after, why in (
            ("a sensor that is torn off", "look", "sensor_battery=4095", "sensor_battery=2098", "FAIL   the battery's temperature"),
            ("a chip that does not take a setting", "charge 5", "stuck=0xbb", "stuck=0", "FAIL   nothing failed"),
            ("a watchdog that does nothing", "watchdog", "watchdog_ms=999999", "watchdog_ms=80000", "FAIL   it stopped by itself, after 35 s")):
        text, code, chip = do(what, before)
        battery(after)
        said = [l for l in text.split("\n") if "FAIL" in l]
        expect(name, code == 1 and why in text and "_FAILED" in said[-1] and chip[0] == "4" and chip[5:7] == ["0", "0"], f"{said}, the chip is left at {chip}")
    stop()
    print(f"{len(fails)} failed: {fails}" if fails else "TRIAL_BATTERY_OK")
    sys.exit(bool(fails))


def without_drivers():
    """start a phone that does not use the drivers for the chip and the screen yet; the chip hangs"""
    stop()
    make_disk(radio=False)
    on_disk("/etc/ztos/f62-graphics")
    start(hung=True)
    answers()
    shell("systemctl is-system-running --wait", 120)
    shell(f"for i in $(seq 60); do {UP} && break; sleep 1; done", 70)


def trial_both():
    without_drivers()
    # the chip first, as on the phone: it is a card as well then, but without a screen
    text = shell("""systemctl stop greetd; dmesg -C; cd /run/zboot.graphics
insmod gpu-sched.ko && insmod panfrost.ko dry=0; insmod drm_dma_helper.ko; insmod f62_display.ko; ls /dev/dri | xargs
cd /run/trial; ./page-test flip=300 | tail -n 1; ./page-test picture off sleep=500 on flip=60 | tail -n 1""", 60)[0].split("\n")
    pace = [float(n) for n in re.findall(r"that is ([\d.]+) a second", " ".join(text[1:]))]
    expect("the screen is found", text[0] == "by-path card1 card2 renderD128" and len(pace) == 2 and min(pace) > 55, f"by page-test, {pace} pictures a second: {text}")

    # And ztMETRO. Mesa has to pair the chip's driver with the screen's and draw into the pictures of that. None gets
    # finished here: each waits until Linux gives the chip up, and only then has its turn on the screen
    text = shell(f"""rm -f {LOG}; systemctl start greetd; for i in $(seq 60); do {UP} && break; sleep 1; done
sed -n 's/.*ztmetro.c.*renderer: \\(.*\\), OpenGL.*/\\1/p' {LOG}
cd /sys/module/f62_display/parameters; echo 0 > drawn; n=$(sed -n 's/^pictures=//p' now); sleep 10; echo $(($(sed -n 's/^pictures=//p' now) - n))
echo $(cat bad drawn; sed -n 's/^\\(lost\\|unsent\\|foreign\\)=//p' now); {UP} && echo up
dmesg | grep -E 'error powering up|Unable to handle|Internal error|BUG:|WARNING:|Oops' | head -n 5""", 100)[0].split("\n")
    expect("ztMETRO, drawn by a chip that hangs", text[0] == "Mali-G76 MC12 (Panfrost)" and int(text[1]) >= 4 and text[2:] == ["0 0 0 0 0", "up"],
           f"the screen's own pictures, none shown before it is given up, none lost, no fault: {text}")
    stop()
    print(f"{len(fails)} failed: {fails}" if fails else "TRIAL_BOTH_OK")
    sys.exit(bool(fails))


def trial_graphics():
    without_drivers()
    runs = lambda: shell(f"pgrep -x ztmetro; ls /dev/dri /sys/module | grep -cE 'render|panfrost|gpu_sched|f62_display'", 10)[0].split()

    def do(what, settings=""):
        text, code = shell(f"{settings} sh /run/trial/on-phone-graphics.sh {what} 2>&1", 150)
        print(text)
        return text, code, runs()

    before = runs()
    text, code, after = do("look")
    expect("look", code == 0 and text.endswith("GRAPHICS_LOOK_OK") and "a Mali-G76, r0p0" in text and "with 12 cores" in text and after == before, f"exit code {code}, {after}")
    shell("/run/trial/gpu-chip off", 10)
    text, code, after = do("look")
    expect("a chip without power", code == 1 and "says who it is: nothing" in text and after == before, f"exit code {code}, {after}")
    shell("/run/trial/gpu-chip on", 10)
    for what in ("chip", "screen"):
        text, code, after = do(what)
        expect(f"{what}, with a chip that hangs", code == 1 and "wrong points" in text and text.endswith(f"GRAPHICS_{what.upper()}_FAILED (1)") and after == before,
               f"exit code {code}, ztMETRO goes on, the drivers are gone: {after}")
    text, code, after = do("screen", "ANY=any PATIENCE=60")
    expect("screen, drawn by the processor", code == 0 and text.endswith("GRAPHICS_SCREEN_OK") and after[1:] == ["1"] and after[0] != before[0], f"exit code {code}, {after}")
    time.sleep(1)
    shot("trial.png")
    text = shell("cd /sys/module/f62_display/parameters; cat is bad", 10)[0].split()
    expect("the display", text[4:] == ["on", "0"], f"no access that nobody should make: {text}")
    stop()
    print(f"{len(fails)} failed: {fails}" if fails else "TRIAL_GRAPHICS_OK")
    sys.exit(bool(fails))


# A router, in the phone because the radio waves are there, but out of its sight. The channel is one that only
# the rules of a country open.
ROUTER = r"""ip netns add router && iw phy phy1 set netns name router && ip netns exec router sh -ec '
w=$(iw dev | sed -n "s/.*Interface //p")
ip link set lo up; ip addr add 192.168.77.1/24 dev $w; ip link set $w up
printf "network={\n ssid=\"Test network\"\n mode=2\n frequency=5180\n key_mgmt=WPA-PSK\n proto=RSN\n pairwise=CCMP\n psk=\"pretended\"\n}\n" > /run/router.conf
wpa_supplicant -B -D nl80211 -i $w -c /run/router.conf -f /run/router.log > /dev/null
dnsmasq -C /dev/null -R -h -A /somewhere.test/192.168.77.1 -i $w -z -F 192.168.77.10,192.168.77.20 -l /run/router.leases -x /run/router.pid'"""
FAULTS = "dmesg | grep -E 'WARNING:|BUG:|Oops|Unable to handle|Internal error|Unknown symbol' | head -n 5"


def radio_test():
    given = lambda: (out / "radio.txt").read_text().splitlines()

    def told(what, seconds, after=0):
        """wait for something the chip was told, after this many others"""
        end = time.time() + seconds
        while time.time() < end:
            for line in given()[after:]:
                if re.match(what, line):
                    return line
            time.sleep(0.2)
        return ""

    def leave():
        shell("systemctl poweroff", 5)
        expect("switching off", True, f"after {off(60):.0f} s")
        stop()
        check()

    # what scripts/ztos-look.sh has to say about the two
    look = "ok() { echo ok $*; }; fail() { echo FAIL $*; }\n" + re.search(r"^for half in wifi bluetooth; do\n.*?^done\n", (port / "scripts/ztos-look.sh").read_text(), re.S | re.M)[0]
    ask = "systemctl is-system-running --wait; systemctl --failed --no-legend --plain | cut -d' ' -f1; cd /var/lib/zboot && grep -H . *; dmesg | sed -n 's/.*zboot| f62-\\(wifi\\|bluetooth\\): /\\1 /p'"
    stop()
    make_disk()
    on_disk("/etc/ztos/f62-graphics", "screen\n")	# there is no graphics chip
    on_disk("/etc/localtime", "/usr/share/zoneinfo/Asia/Calcutta", link=True)	# the old name, which Android has
    run("debugfs", "-w", "-R", "mkdir /var/lib/zboot", f"{LU0}?offset={json.loads(STATE.read_text())['first']}")
    on_disk("/var/lib/zboot/module", "33-51\n")	# the simulated radio cannot tell what it is in
    start(radio=True)
    answers()
    text = shell(ask, 120)[0].split("\n")
    expect("the start", text == ["running", "bluetooth:trying 1", "module:33-51", "wifi:trying 1", "wifi on: wlp1s0, module unknown, by the rules of IN",
                                 "bluetooth on, with the firmware for module 33-51"], text)
    shell(f"for i in $(seq 90); do {UP} && break; sleep 1; done", 100)
    own = shell("cat /sys/class/net/wlp1s0/address", 10)[0]
    firmware_there = hashlib.sha256((IMAGE.parent / "root/usr/lib/firmware/brcm/bcm4375B1_semco_sem.hcd").read_bytes()).hexdigest()
    address = told("address", 1).split()[-1:]
    expect("addresses", own[:3] == "02:" and address and address[0][:3] == "02:" and address != [own], "one each that no other phone has")
    expect("Bluetooth's firmware", f"firmware {firmware_there}" in given() and "speed 3000000" in given(), "it got through whole, at 3 Mbaud")

    text, code = shell(ROUTER, 30)
    expect("a router", code == 0, text or "it is on the air at 5180 MHz")
    join = "nmcli -w 25 device wifi connect 'Test network' password %s > /dev/null 2>&1"
    text = shell(f"for i in $(seq 10); do nmcli -t -f SSID,SECURITY device wifi list --rescan yes | grep Test && break; sleep 1; done; {join % 'notthisone'}; echo $?; nmcli connection delete id 'Test network' > /dev/null", 60)[0].split("\n")
    expect("a wrong password", text == ["Test network:WPA2", "4"], text)
    text = shell(f"{join % 'pretended'}; echo $?; ping -c 3 -i 0.2 -W 2 somewhere.test | grep -o ' 0% packet loss'; f62-wifi", 60)[0].split("\n")
    expect("Wi-Fi", text[:3] == ["0", " 0% packet loss", "the chip is on, in a module unknown, by the rules of IN"] and text[3].startswith("connected at 5180 MHz"), text)

    # from which address to which. The simulated radio cannot carry this, so the phone asks itself
    text = shell("a=$(ip -4 -br addr show wlp1s0 | awk '{print $3}'); a=${a%/*} c=172.16.42.1; for p in \"$a $a\" \"$c $a\" \"$a $c\" \"$c $c\"; do "
                 "ssh -n -b ${p% *} -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null ztos@${p#* } id 2>&1 | grep -o '(publickey.*)\\|uid=.*'; done", 40)[0].split("\n")
    expect("a login over Wi-Fi", text == ["(publickey)"] * 3 + ["(publickey,password)"], f"with a key; the password everybody knows is good over the cable only: {text}")

    # Bluetooth by ztOS's own page, which looks for devices again every 15 s
    ready, seen = unlock(), len(given())
    time.sleep(3)
    touch((200, 285))
    shell("for i in $(seq 40); do pgrep -x ztsettings > /dev/null && break; sleep 0.25; done", 20)
    for i in range(3):
        time.sleep(4)
        touch((205, 1530))
        if told("looks", 12, seen):
            break
    seen = len(given())
    ready = ready and told("looks", 30, seen)	# what the first look found is on the screen now
    touch((250, 850))
    t, seen = time.time(), len(given())	# the search goes on for 8 s, and to connect takes 3 more
    expect("a tap on the speaker", ready and told("connects 00:1a:7d:11:22:33", 10, seen), f"it does not wait for the search to end: {time.time() - t:.1f} s")
    text = shell("for i in $(seq 60); do f62-bluetooth | grep -q ' 1 connected' && break; sleep 0.5; done; f62-bluetooth", 50)[0].split("\n")
    expect("paired and connected", text[1:] == ["1 devices are paired, 1 connected"], text)
    time.sleep(6)
    shot("radio.png")
    tone = "import math, struct, wave; w = wave.open('/run/tone.wav', 'wb'); w.setparams((2, 2, 48000, 0, 'NONE', '')); w.writeframes(b''.join(struct.pack('<h', int(9000 * math.sin(i * .0576))) * 2 for i in range(240000)))"
    text = shell(f"python3 -c \"{tone}\"; runuser -u ztos -- env XDG_RUNTIME_DIR=/run/user/1000 timeout 40 pw-play /run/tone.wav; echo $?", 60)[0]
    heard = told("heard", 30, seen)
    loud = float((heard.split() or ["0", "0"])[-2])
    expect("music", text == "0" and 4.8 < loud < 5.2, f"five seconds of a tone; the speaker {heard or 'heard nothing'}")	# then silence, until it may rest
    seen, speaker = len(given()), "00:1A:7D:11:22:33"
    text = shell(f"grep -c LinkKey /var/lib/bluetooth/*/{speaker}/info; bluetoothctl info {speaker} | grep -o '^[[:space:]]Bonded: .*' | xargs; bluetoothctl show | grep -o 'Pairable: .*'; "
                 f"for do in disconnect connect; do bluetoothctl $do {speaker} > /dev/null; sleep 3; f62-bluetooth | tail -n 1; done", 60)[0].split("\n")
    keys = [l for l in given()[seen:] if l.endswith(" key")]
    expect("still paired after a break", text == ["1", "Bonded: yes", "Pairable: no", "1 devices are paired, 0 connected", "1 devices are paired, 1 connected"] and
           keys == ["the old key"], f"{text}, {keys}")
    text = shell(look, 20)[0].split("\n")
    expect("ztos-look.sh", len(text) == 2 and text[0].startswith("ok wifi: the chip is on") and "connected at 5180 MHz" in text[0] and
           text[1].startswith("ok bluetooth: the chip is on") and text[1].endswith(" 1 connected"), text)
    text = shell(f"bluetoothctl remove 00:1A:7D:11:22:33 > /dev/null; f62-bluetooth; {FAULTS}", 20)[0].split("\n")
    expect("forgotten", text[1:] == ["0 devices are paired, 0 connected"], text)
    leave()

    print("-- and with a chip that does not answer. The driver for its PCI port is the phone's own this time")
    start(silent=True)
    answers()
    text = shell(ask, 180)[0].split("\n")
    expect("the start", text == ["degraded", "f62-bluetooth.service", "f62-wifi.service", "module:33-51", "wifi the chip does not answer: once more",
                                 "wifi off, because the chip does not answer", "bluetooth off, because the chip does not answer"], text)
    text, code = shell(f"for i in $(seq 90); do {UP} && break; sleep 1; done; {UP} && {FAULTS}", 100)
    expect("the rest", code == 0 and not text, text or "ztMETRO is up, and nothing went wrong in the kernel")
    text = shell(look, 20)[0].split("\n")
    expect("ztos-look.sh", text == ["FAIL wifi: Wi-Fi is not on: off, because the chip does not answer",
                                    "FAIL bluetooth: Bluetooth is not on: off, because the chip does not answer"], text)
    leave()
    print(f"{len(fails)} failed: {fails}" if fails else "RADIO_TEST_OK")
    sys.exit(bool(fails))


def everything():
    def up():
        """wait for the system, then for its interface"""
        answers()
        answer = dict(l.split(": ", 1) if ": " in l else (l.rstrip(":"), "") for l in shell(ASK, 120)[0].splitlines() if ":" in l)
        text, code = shell(f"for i in $(seq 90); do {UP} && break; sleep 1; done; {UP}", 100)
        expect("interface", code == 0, f"ztMETRO is up {time.time() - float((out / 'started').read_text()):.0f} s after switching on")
        return answer

    def leased():
        """wait for the computer at the other end to have its address; a new system's first one takes a while"""
        lease = "cut -d' ' -f3 /run/zboot-usb-dhcp.leases 2>/dev/null"
        t = time.time()
        text = shell(f"for i in $(seq 80); do {lease} | grep -qx 172.16.42.2 && break; sleep 0.25; done; cat /sys/class/net/usb0/carrier; {lease}", 30)[0]
        there, what = text.split() == ["1", "172.16.42.2"], f"{' '.join(text.split())} after {time.time() - t:.1f} s"
        if not there:	# who did not answer whom?
            what += "; " + "; ".join(shell("systemctl is-active zboot-usb-dhcp; ip -br addr; nmcli -t -f DEVICE,STATE,CONNECTION device; "
                                           "journalctl -b -o short-monotonic -u zboot-usb-dhcp -u zboot-usb-gadget -u NetworkManager | grep -iE 'dhcp|usb|enx|lease|start' | tail -n 40", 20)[0].split("\n"))
        return there, what

    def speed(a, on):
        got = f"{a['policies'] or 'not set by anything'}, {a['governors'] or 'no governor'}, driver {a['driver'] or 'not loaded'}, allowed {a['guard'].split('allowed=')[-1]}"
        want = ("policy0 policy4 policy6", "schedutil schedutil schedutil", "Y N", "1950/2400/2080") if on else ("", "", "", "-")
        # nothing is there: the shell's complaint is the answer
        have = tuple("" if "No such file" in a[k] else a[k] for k in ("policies", "governors", "driver")) + (a["guard"].split("allowed=")[-1],)
        expect("the processor's speed", have == want, got if have != want else "follows the load and the temperature, up to 1950/2400/2080 MHz" if on else "stays as it is")

    def memory(a):
        """does its speed follow the processor's, and does the storage sleep in between?"""
        # The simulated phone draws with its processor, and is never idle: its cores are held at their lowest speed for a moment
        text = shell("""cd /sys/devices/system/cpu/cpufreq; M=/sys/module/f62_memory/parameters
most() { for p in 0 4 6; do echo $1 > policy$p/scaling_max_freq; shift; done; }
now() { cut -d' ' -f1 $M/now_khz; }
for i in 1 2 3 4 5 6; do most 442000 507000 520000; sleep 0.7; low=$(now); [ $low = 421000 ] && break; done; cat $M/need
most 1950000 2400000 2080000; for i in $(seq 20); do sleep 0.2; [ $(now) -gt 1000000 ] && break; done; echo $low $(now)""", 30)[0].split("\n")
        low, high = (text[-1].split() + ["0"] * 2)[:2]
        expect("the memory's speed", re.match(r"memory \d+ MHz, buses \d+ MHz, .* \d+ changes", a["slow"]) and "nothing is changed" not in a["slow"] and
               low == "421000" and int(high) > 1000000 and "graphics 0" in text[0], f"with slow cores {low} kHz ({text[0]}), then {high}; before that: {a['slow']}")
        # the storage wakes up for each of these files, once to write it and once to read it from there again
        text = shell("for i in 1 2 3 4 5 6; do dd if=/dev/urandom of=/root/file-$i bs=64k count=4 conv=fsync 2> /dev/null; sum=$(sha256sum < /root/file-$i); sleep 0.6; "
                     "echo 3 > /proc/sys/vm/drop_caches; [ \"$(sha256sum < /root/file-$i)\" = \"$sum\" ] && echo right; sleep 0.4; done | wc -l; rm -f /root/file-[1-6]; "
                     "f62-storage; cat /sys/module/ufs_exynos9820/parameters/bad; dmesg | grep -ciE 'hibern8 .* failed|ufshcd_(abort|err_handler)|link is broken'", 60)[0].split("\n")
        slept = re.match(r"it did (\d+) times", text[2]) if len(text) == 5 else None
        expect("a storage that sleeps", slept and int(slept[1]) > 4 and text[:2] == ["6", "it may sleep after 150 ms"] and text[3:] == ["0", "0"],
               f"files written and read again, all right, with the link asleep in between: {'; '.join(text)}")

    def power(*lines, seconds=15):
        """wait until ztOS's power manager says all of these"""
        there = " && ".join(f"grep -qE '^{l}$' /run/zrnperfd.ib" for l in lines)
        text, code = shell(f"for i in $(seq {seconds * 4}); do {there} && break; sleep 0.25; done; grep ^power_ /run/zrnperfd.ib; {there}", seconds + 10)
        return code == 0, " ".join(text.split())

    def requests(some):
        count, bad, left, pause, chip = asked()
        expect("requests to the power firmware", (count > 20) == some and not bad and left == firmware.BOOT,
               f"{count}, {len(bad)} of them wrong {bad[:3] or ''}; at the end it is at {left}; {pause}")
        long = [b - a if b else 99999 for a, b in chip[2]]
        expect("to the power chip", (chip[0] > 5) == some and not chip[1] and all(n < 700 for n in long),
               f"{chip[0]}, all for its clock and the motor, which ran {len(long)} times, for {sorted(long)[-1:] or 0} ms at most {chip[1][:3] or ''}")

    def panel():
        """is it on; accesses to the display nobody should make, and pictures changed while they were shown"""
        text = shell("cd /sys/module/f62_display/parameters; cat is bad drawn", 10)[0].split()
        return (text[4], text[5:]) if len(text) == 7 else ("no driver", text)

    def light(seconds=0):
        """does the panel sleep, and how bright is it: what the simulated one has been told, and what the shell thinks"""
        time.sleep(seconds)
        return shell("cat /sys/module/f62_display/parameters/panel /sys/class/backlight/f62-panel/brightness | xargs", 10)[0].split()

    def clock(a):
        there = shell("echo $(($(cat /sys/class/rtc/rtc0/since_epoch) - $(date +%s))) $(($(date +%s) - 1798616296 - $(cut -d. -f1 /proc/uptime)))", 10)[0].split()
        expect("the clock", re.match("f62-powerchip \\S+ the clock says 2026-12-30 .*, as the system does the motor ran \\d+ times$", a["clock"]) and len(there) == 2 and
               abs(int(there[0])) <= 1 and -1 <= int(there[1]) < 20, f"{a['clock']}; {there}")

    on = "236 240"	# both of the touchscreen's supplies, with Samsung's voltages
    stop()
    make_disk(radio=False)
    start(hung=True)
    a = up()
    expect("system", a["state"] == "degraded" and re.fullmatch(r"f62-graphics\.service [^.]*", a["failed"]), f"{a['state']}, failed services: {a['failed'] or 'none'}")
    expect("a graphics chip that hangs", re.match("the processor draws, because of the graphics chip: .* into the one picture S-Boot set up$", a["drawing"]) and
           a["doors"] == "by-path card0", a["drawing"])
    expect("kernel", a["kernel"] == "known", "the image's system belongs to this kernel")
    expect("cores", a["cores"] == "0-7", a["cores"])
    dev, kind, mode, size = (a["root"].split() + [""] * 4)[:4]
    expect("root", (dev, kind, mode) == ("/dev/sda33", "ext4", "rw") and int(size[:-1]) > 100, a["root"])
    expect("writable", sorted(a["writable"].split()) == ["sda", "sda33"], a["writable"])
    expect("other partitions", a["foreign"].endswith("refused") and "0 bytes" in a["foreign"], f"root's write to one of them: {a['foreign'][:90]}")
    expect("guard", a["guard"].startswith("active temperature=") and "state=normal" in a["guard"], a["guard"])
    expect("deadman", a["hold"] == "/run/zboot.hold", "the 10-minute restart is called off")
    expect("USB network", a["usb"] == "172.16.42.1/24" and a["ssh"].startswith("SSH-2.0-OpenSSH"), f"{a['usb']}, {a['ssh']}")
    expect("the computer's address", *leased())
    expect("login", "Permission denied (publickey,password)" in a["nokey"] and "uid=" not in a["nokey"], "nobody gets in as root without a key; over the cable a password may be tried")
    expect("touchscreen", a["touch"] == "s6sy761" and a["supplies"] == on, f"{a['touch']}, supplies {a['supplies']}")
    expect("brightness", "No such file" in a["brightness"], "nobody can set it as long as S-Boot's picture is used")
    clock(a)
    memory(a)
    expect("the parts that rest", a["rests"].startswith("not loaded: "), a["rests"])
    expect("the motor", a["motor"].endswith("f62-vibrator") and '"/dev/input/event' in a["motor"], a["motor"])
    expect("memory", 7000 < int(a["memory"]) < 8082, f"{a['memory']} MB")
    speeds = "No such file" not in a["most"]	# whether the image comes with /etc/ztos/f62-speed
    speed(a, speeds)
    # The driver looks for the temperature sensors where the phone has them, and that is not here. So with
    # "charge" it must not charge, and with "level" the chip keeps what S-Boot left in it.
    chip = {"level": "5 1 450 4350 500 0", "charge": "4 1 550 4150 475 0"}.get(a["asked"], "?")
    expect("battery", a["battery"] == ("50 Charging 1" if a["asked"] == "level" else "50 Not charging 1") and a["chip"].startswith(chip),
           f"{a['battery']}; asked to {a['asked']}, the chip has {a['chip']}")
    expect("heat guard", a["zones"] == "0", "it does not take the battery's temperature for the processor's")
    expect("unlock", unlock(), "by a finger that slides up")
    for word in ("screen off", "screen on"):
        mark()
        key("power")
        expect("power button", logged(word), word)
    time.sleep(3)
    shot("all.png")
    shell("echo kept > /home/ztos/kept; echo 1950 2400 2080 > /etc/ztos/f62-speed; "
          "echo charge cmgp=0x50200000 every_ms=500 > /etc/ztos/f62-battery; echo screen > /etc/ztos/f62-graphics; "
          "echo on buses memories clocks cores display graphics npu1 npu0 dsps dspm vra2 isplp isphq isppre iva mfc g2d > /etc/ztos/f62-rest; f62-clock buzz; systemctl reboot", 5)
    expect("restart", True, f"after {off(60):.0f} s")
    requests(speeds)
    kept = kept_log()
    last = [l for l in kept if re.search("zguard: the watchdog restarts the phone in 10 s|reboot: Restarting system", l)]
    expect("log for recovery", len(last) == 2 and "zguard" in last[0] and any("systemd[1]" in l for l in kept),
           f"the kernel's last {len(kept)} lines survive, from the start to {last[-1:]}")
    stop()
    check()

    print("-- switched off for real, then on with the power button, no cable")
    start(cold=True)
    a = up()
    expect("second start", a["state"] == "running" and not a["failed"] and shell("cat /home/ztos/kept", 10)[0] == "kept", f"{a['state']}, and the file written before is there")
    expect("no cable", a["cable"] == "not attached", a["cable"])
    speed(a, True)
    memory(a)
    expect("the parts that rest", a["rests"] == "Samsung's settings for: buses memories clocks cores display graphics; "
           "switched off: npu1 npu0 dsps dspm vra2 isplp isphq isppre iva mfc g2d; on: vts aud dpu g3d 0", a["rests"])
    note = "cat /var/lib/zboot/{speed,memory,storage,rest,battery,clock,graphics} 2>/dev/null | xargs"
    text = shell(f"systemctl is-active f62-good.timer; {note}; systemctl start f62-good; {note}; ls /var/lib/zboot", 20)[0].split("\n")
    expect("a good start", text in (["active", " ".join(["trying 1"] * 7)], ["active"]), f"noted: {text}")
    expect("battery", a["battery"] == "50 Discharging 0" and a["chip"] == "4 1 550 4270 475 0 0", f"{a['battery']}; the chip has {a['chip']}")
    expect("touchscreen", a["touch"] == "s6sy761" and a["supplies"] == on, f"{a['touch']}, supplies {a['supplies']}")
    expect("the screen's own driver", re.match(r"the processor draws [1-9]\d* pictures so far", a["drawing"]) and a["doors"] == "by-path card1", a["drawing"])
    shell("echo 0 > /sys/module/f62_display/parameters/drawn", 10)	# what draws during the start changes the picture that is shown
    expect("brightness", a["brightness"] == "511 video 664 /run/ztos-panel-bl", a["brightness"])
    level = lambda percent: round((percent - 18.03) / (100 - 18.03) * 511)	# the shell's scale, see ramp_level_for() there
    have = [light()]
    for percent in (30, 80):
        shell(f"echo brightness {percent} > /run/user/1000/ztmetro.ctl", 10)
        have.append(light(3))
    expect("the shell sets it", [h[-1] for h in have] == [str(level(p)) for p in (50, 30, 80)] and all(h[0] == "awake" for h in have) and len({h[1] for h in have}) == 3,
           f"50, 30 and 80 % on its scale: {have}")
    for word in ("off", "on"):
        mark()
        key("power")
        said, now = logged(f"screen {word}"), light(2)
        expect("power button", said and panel() == (word, ["0", "0"]) and now[:2] == (["awake", have[2][1]] if word == "on" else ["asleep", "-1"]),
               f"the panel is {panel()[0]} and {now[0]}" + ", as bright as before" * (word == "on"))
    clock(a)
    expect("unlock", unlock(), "by a finger that slides up")
    time.sleep(3)	# until the lock screen is gone
    shot("on-battery.png")
    battery("load=1700")
    ok, text = power("power_ma 1[67][0-9]{2}", "power_level 0")
    time.sleep(3)
    expect("1700 mA out of it", ok and power("power_level 0", seconds=1)[0], f"ztOS lets it: {text}")
    battery("load=2600")
    expect("2600 mA", *power("power_level [1-5]"))
    cable(True)
    expect("cable plugged in later", *leased())
    expect("no brake with a cable", *power("power_ma 0", "power_level 0"))
    battery("load=300")
    text = shell("for i in $(seq 40); do grep -qx Charging /sys/class/power_supply/max170xx_battery/status && break; sleep 0.25; done; f62-battery", 20)[0]
    expect("it charges", "mA into it" in text and "charging, up to 475 mA from the cable, 550 mA into it, 4270 mV" in text, text.replace("\n", "; "))
    time.sleep(2)
    shot("charging.png")
    cable(False)	# this controller never says that nothing is attached any more, so by the network's link
    text, code = shell("for i in $(seq 40); do grep -qx 0 /sys/class/net/usb0/carrier && break; sleep 0.25; done; cat /sys/class/net/usb0/carrier", 20)
    expect("and unplugged", text == "0", f"link {text}")
    bad = shell("cat /sys/module/i2c_exynos5/parameters/{bad,harm} | xargs", 10)[0]
    battery("level=80")
    time.sleep(2)
    shot("low.png")
    expect("the screen", panel() == ("on", ["0", "0"]), f"no wrong access to the display, no picture changed while it was shown: {panel()}")
    battery("level=0")
    expect("an empty battery", True, f"it switches itself off, after {off(60):.0f} s")
    # only what is urgent gets there, so not the driver's word that it has left the chip in order: run-emulator.py --battery sees that
    kept = [l for l in kept_log() if re.search("HARDWARE PROTECTION|zguard: told to stop|reboot: Power down", l)]
    expect("in good order", len(kept) == 3 and "the battery is empty" in kept[0] and "zguard" in kept[1] and bad == "0 0", f"{kept}, {bad}")
    requests(True)
    stop()
    check()

    print("-- the same, but never connected until it is switched off again; and as if the start before had crashed")
    for what in ("speed", "memory", "storage", "rest", "battery", "clock", "graphics"):
        on_disk(f"/var/lib/zboot/{what}", "trying 1\n")
    start(cold=True)
    answers()
    text, code = shell("systemctl is-system-running --wait", 90)
    expect("third start", text == "running", text)
    text = shell(f"{note}; dmesg | grep -c 'the last start .* goes without'; ls /sys/class/power_supply /sys/devices/system/cpu/cpufreq | xargs; f62-graphics | xargs", 20)[0].split("\n")
    expect("without the drivers", text == [" ".join(["failed 1"] * 7), "7", "/sys/class/power_supply: /sys/devices/system/cpu/cpufreq:",
                                           "the processor draws into the one picture S-Boot set up"], text)
    shell("systemctl poweroff", 5)
    expect("switching off", True, f"after {off(60):.0f} s")
    requests(False)
    stop()
    check()
    print(f"{len(fails)} failed: {fails}" if fails else "SYSTEM_TEST_OK")
    sys.exit(bool(fails))


if args.what == "disk":
    alive()
    make_disk()
elif args.what == "start":
    alive()
    start("cold" in args.args, "hung" in args.args, "radio" in args.args, "silent" in args.args)
elif args.what == "graphics":
    if alive():
        die("the phone is running")
    on_disk("/etc/ztos/f62-graphics", " ".join(args.args) + "\n")
    on_disk("/var/lib/zboot/graphics")	# whatever happened before, the next start is with it
elif args.what == "check":
    check()
elif args.what == "stop":
    print("stopped" if stop() else "was not running")
elif args.what == "all":
    everything()
elif args.what == "radio":
    radio_test()
elif args.what == "trial":
    trial()
elif args.what == "trial-battery":
    trial_battery()
elif args.what == "trial-graphics":
    trial_graphics()
elif args.what == "trial-both":
    trial_both()
elif args.what == "check-script":
    stop()
    make_disk(system=False)
    start()
    t = time.time()
    while shell("echo here", 3)[1] != 0:
        if time.time() - t > 60:
            shot("stuck.png")
            die("no rescue shell")
    text, code = shell("sh /ztos-check.sh", 240)
    print(text)
    serial = shell("grep -q 'serial: shell on ttyGS0' /run/zboot.log", 10)[1] == 0
    print("ok     and there is a shell on the USB serial port too" if serial else "FAIL   no shell on the USB serial port")
    shot("check-script.png")
    stop()
    same = outside(os.open(LU0, os.O_RDONLY), 0, 0, DISK * 1024) == json.loads(STATE.read_text())["all"]
    print("ok     the storage is the same as before, byte for byte" if same else "FAIL   the storage has changed")
    ok = same and serial and code == 0
    print("CHECK_SCRIPT_OK" if ok else f"CHECK_SCRIPT_FAILED ({code})")
    sys.exit(not ok)
elif not alive():
    die("the phone is off")
elif args.what == "sh":
    text, code = shell(" ".join(args.args), args.seconds)
    print(text)
    if code is None:
        print(f"[no end within {args.seconds:.0f} s]")
    sys.exit(code or 0 if code is not None else 124)
elif args.what == "battery":
    battery(*args.args)
elif args.what == "cable":
    cable({"in": True, "out": False}[args.args[0]])
elif args.what == "shot":
    shot(args.args[0])
elif args.what == "tap":
    touch(tuple(map(float, args.args[:2])))
elif args.what == "log":
    print("\n".join(kept_log()))
elif args.what == "off":
    print(f"off after {off(args.seconds):.0f} s")
elif args.what == "key":
    key(args.args[0], *map(float, args.args[1:]))
elif args.what == "swipe":
    p = list(map(float, args.args))
    touch(*zip(p[::2], p[1::2]))
