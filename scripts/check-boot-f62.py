#!/usr/bin/env python3
"""Check a finished F62 test image before anyone flashes it.

  check-boot-f62.py [--storage | --touch | --ztos] --image <new image> --ref <the phone's boot.img> --work <build folder> --port <this port>

Stops at the first thing that is not as it should be. It cannot tell whether
the image starts on a phone, only that it is what the build meant to make.
--storage is for the image that may read the internal storage, --touch for the
one with the touchscreen, --ztos for the one that starts ztOS.
"""
import argparse
import gzip
import importlib.util
import re
import struct
import subprocess
import sys
from pathlib import Path

BOOT_PART_SIZE = 61865984
OKAY = {"interrupt-controller@10101000", "phy@10b00000", "usb@10c00000", "syscon@13c10000",
        "system-controller@15860000", "i2c@15d60000", "pinctrl@15850000"}
UFS = ("SCSI", "BLK_DEV_SD", "SCSI_UFSHCD", "SCSI_UFSHCD_PLATFORM")	# with --storage these and no other
STORAGE = UFS + ("MMC", "SCSI_UFSHCD_PCI", r"SCSI_UFS_\w+", "RPMB", "USB_STORAGE", "USB_F_MASS_STORAGE",
                 "USB_CONFIGFS_MASS_STORAGE", "MTD", "ATA", "BLK_DEV_NVME", "VIRTIO_BLK",
                 "BLK_DEV_BSG", "CHR_DEV_SG", "CHR_DEV_ST", "BLK_DEV_SR")
POWER_CHIPS = ("MFD_SEC_CORE", "MFD_SEC_I2C", "MFD_SEC_ACPM", "REGULATOR_S2MPS11", "CHARGER_MAX77705")

# every busybox command the startup scripts call
APPLETS = """sh mkdir mount sed uname cat awk sleep ls head cut ln touch cp rm sync setsid ifconfig udhcpd
telnetd dmesg insmod devmem i2cget i2cset i2ctransfer taskset""".split()
ZUFS_APPLETS = "blockdev grep zcat sha256sum tail".split()
ZTOUCH_APPLETS = "usleep rmdir".split()
ZTOS_APPLETS = "dd od readlink findfs killall switch_root".split()
# what an SM-E625F's live tree keeps for its firmware, read on 29 December 2026
FIRMWARE = {"sec_debug_magic": (0x80000000, 0x1000), "kaslr": (0x80001000, 0x1000), "el2_code": (0x87000000, 0x200000),
            "secure_camera": (0x96000000, 0x2200000), "camera_contig": (0x98200000, 0xe00000), "seclog": (0xc0000000, 0x80000),
            "modem_spare": (0xd0000000, 0x1600000), "log_pstore": (0xeb308000, 0x8000), "log_s2d": (0xeb310000, 0x1500000),
            "log_arraydump": (0xec810000, 0xa00000), "modem_if": (0xf0000000, 0xb900000), "cp_ram_logging": (0xfb900000, 0x2000000),
            "debug_snapshot": (0xfd900000, 0x2700000), "sec_rdx_bootdev": (0x880000000, 0xad00000), "el2_earlymem": (0x9fd800000, 0x2800000)}
BANKS = [(0x80000000, 0x3ab00000), (0xc0000000, 0x20000000), (0xe1900000, 0x1e700000), (0x880000000, 0x80000000),
         (0x900000000, 0x80000000), (0x980000000, 0x80000000)]

ap = argparse.ArgumentParser()
what = ap.add_mutually_exclusive_group()
what.add_argument("--storage", action="store_true")
what.add_argument("--touch", action="store_true")
what.add_argument("--ztos", action="store_true")
for a in ("image", "ref", "work", "port"):
    ap.add_argument(f"--{a}", required=True, type=Path)
args = ap.parse_args()
if args.ztos:	# it has both
    args.storage = args.touch = True

spec = importlib.util.spec_from_file_location("mkboot_v2", args.port / "scripts/mkboot-v2.py")
mk = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True
spec.loader.exec_module(mk)

KOUT = args.work / "linux-7.3.7/out-f62"
STAGE = args.work / "uniloader-stage"
DTB = STAGE / "blob/dtb"


def need(cond, ok, bad):
    if not cond:
        sys.exit(f"check-boot-f62: FAIL: {bad}")
    print(f"ok     {ok}")


def sh(*cmd):
    return subprocess.run(cmd, check=True, capture_output=True, text=True).stdout


def cells(node, prop):
    v = [int(x, 16) for x in sh("fdtget", "-t", "x", str(DTB), node, prop).split()]
    return v


def cpio(data):
    """path -> (mode, content) of a newc archive, the format of the kernel's startup files"""
    out, at = {}, 0
    while True:
        if data[at:at + 6] not in (b"070701", b"070702"):
            sys.exit("check-boot-f62: FAIL: the startup archive cannot be read")
        f = [int(data[at + 6 + 8 * i:at + 14 + 8 * i], 16) for i in range(13)]
        name = data[at + 110:at + 110 + f[11]].split(b"\0")[0].decode()
        body = (at + 110 + f[11] + 3) & ~3
        if name == "TRAILER!!!":
            return out
        out["/" + name.lstrip("/")] = (f[1], data[body:body + f[6]])
        at = (body + f[6] + 3) & ~3


def applets(bb):
    """the command table of a busybox binary"""
    at, names = bb.find(b"[\0[[\0"), []
    for n in bb[at:at + 16384].split(b"\0") if at > 0 else []:
        if not n:
            break
        names.append(n.decode("ascii", "replace"))
    return names


# --- the image around the kernel ------------------------------------------------
data, ref = args.image.read_bytes(), args.ref.read_bytes()
h, parts = mk.parse(data, args.image.name)
rh, rparts = mk.parse(ref, args.ref.name)
need(len(data) <= BOOT_PART_SIZE, f"fits BOOT: {len(data)} of {BOOT_PART_SIZE} bytes ({len(data) * 100 // BOOT_PART_SIZE} %)",
     f"{len(data)} bytes, BOOT has {BOOT_PART_SIZE}")
changed = [f for f in mk.FIELDS if h[f] != rh[f] and f not in ("kernel_size", "id")]
need(not changed, "header: only the kernel's size and the id differ from the phone's own",
     f"header fields changed: {changed}")
need(all(parts[p] == rparts[p] for p in mk.PARTS if p != "kernel"), "ramdisk and device trees are the phone's own",
     "a part other than the kernel changed")

# --- what is in the kernel slot ------------------------------------------------
loader = (STAGE / "uniLoader").read_bytes()
image, dtb = (STAGE / "blob/Image").read_bytes(), DTB.read_bytes()
need(parts["kernel"] == loader, "the kernel slot holds the uniLoader just built", "the kernel slot is not the uniLoader")
need(image == (KOUT / "arch/arm64/boot/Image").read_bytes(), "it carries the kernel just built", "stale kernel in the loader")
at_k, at_d = loader.find(image), loader.find(dtb)
need(at_k > 0 and at_k % 4096 == 0 and at_d > 0 and at_d % 4096 == 0, "kernel and device tree found in it, page aligned",
     "kernel or device tree not found in the loader")

# --- where everything lands in memory -------------------------------------------
conf = dict(re.findall(r"^(CONFIG_\w+)=(.*)$", (STAGE / ".config").read_text(), re.M))
num = lambda k: int(conf[f"CONFIG_{k}"], 0)
syms = {n: int(a, 16) for a, _, n in (l.split() for l in sh("aarch64-linux-gnu-nm", str(STAGE / "uniLoader.o")).splitlines()
                                       if len(l.split()) == 3)}
need(image[56:60] == b"ARM\x64", "the kernel has an arm64 header", "no arm64 kernel header")
text_offset, image_size = struct.unpack_from("<QQ", image, 8)
need(text_offset == 0 and num("PAYLOAD_ENTRY") % 0x200000 == 0, "the kernel's load address is 2 MB aligned",
     "wrong kernel load address")
used = {"loader": (num("TEXT_BASE"), max(syms["_stack_end"], syms["__bss_end"])),
        "kernel": (num("PAYLOAD_ENTRY"), num("PAYLOAD_ENTRY") + image_size),
        "empty ramdisk": (num("RAMDISK_ENTRY"), num("RAMDISK_ENTRY") + 4096)}
mem = cells("/memory@80000000", "reg")
banks = [((mem[i] << 32) | mem[i + 1], (mem[i] << 32) + mem[i + 1] + mem[i + 2]) for i in range(0, len(mem), 3)]
reserved = {}
for n in sh("fdtget", "-l", str(DTB), "/reserved-memory").split():
    hi, lo, size = cells(f"/reserved-memory/{n}", "reg")[:3]
    reserved[n] = ((hi << 32) | lo, ((hi << 32) | lo) + size)
for name, (a, b) in used.items():
    need(any(lo <= a and b <= hi for lo, hi in banks), f"{name} at {a:#x}-{b:#x}: inside memory",
         f"{name} {a:#x}-{b:#x} is outside {[(hex(x), hex(y)) for x, y in banks]}")
    others = {**reserved, **{k: v for k, v in used.items() if k != name}}
    hit = [k for k, (x, y) in others.items() if a < y and x < b]
    need(not hit, f"{name}: touches no reserved area", f"{name} overlaps {hit}")
known = [(a, a + n) for a, n in BANKS]
need(banks == (known if args.ztos else known[:2]), f"memory: {len(banks)} of the {len(known)} banks S-Boot lists, "
     f"{sum(b - a for a, b in banks) >> 20} MB", f"memory banks: {[(hex(a), hex(b)) for a, b in banks]}")
lost = [n for n, (a, size) in FIRMWARE.items() if any(a < hi and lo < a + size for lo, hi in banks)
        and not any(x <= a and a + size <= y for x, y in reserved.values())]
need(not lost, "what the firmware keeps there is kept from Linux", f"Linux would use {lost}")

# --- the screen -----------------------------------------------------------------
fb = "/chosen/framebuffer@ca000000"
at = syms["f62_fb"] - num("TEXT_BASE")	# struct video_info, as compiled into the loader
lfb = struct.unpack_from("<7i4xQ", loader, at)
w, ht, stride = (cells(fb, p)[0] for p in ("width", "height", "stride"))
need((w, ht, stride) == (1080, 2400, 4320) and cells(fb, "reg") == [0, lfb[7], w * ht * 4] and lfb[1:4] == (w, ht, 4),
     f"screen {w}x{ht} at {lfb[7]:#x}, the same in loader and kernel", f"loader and kernel disagree on the screen: {lfb}")

# --- what the kernel may touch ----------------------------------------------------
nodes = sh("fdtget", "-l", str(DTB), "/soc@0").split()
on = {n for n in nodes if sh("fdtget", "-d", "okay", str(DTB), f"/soc@0/{n}", "status").strip() == "okay"}
okay = OKAY | ({"ufs@13d60000"} if args.storage else set()) | ({"i2c@104b0000"} if args.touch else set()) | (
    {"sram@2039000", "mailbox@15900000", "gpu@18500000", "display@19030000", "pcie@13ed0000", "syscon@10821000", "usi@108400c0",
     "pinctrl@10430000", "pinctrl@15c30000"} if args.ztos else set())
need(on == okay, "only USB, the buttons and the USB switch's bus are on; storage is " + ("too" if args.storage else "off") +
     (", the touchscreen's bus is too" if args.touch else "") + (", the power firmware, the graphics chip, the screen and the radio chip" if args.ztos else ""),
     f"unexpected: {sorted(on ^ okay)}")
need(not sh("fdtget", "-l", str(DTB), "/soc@0/i2c@15d60000").split(), "no driver is attached to the charger chip",
     "a chip is described on the charger's bus")
if args.touch:
    bus = "/soc@0/i2c@104b0000"
    chips = sh("fdtget", "-l", str(DTB), bus).split()
    need(chips == ["touchscreen@48"], "the touchscreen is alone on its bus", f"on the touchscreen's bus: {chips}")
    supplies = [p for p in sh("fdtget", "-p", str(DTB), f"{bus}/touchscreen@48").split() if p.endswith("-supply")]
    need(not supplies, "the kernel is given no supply to switch for it", f"the kernel would switch {supplies}")
if args.ztos:
    pmu = cells("/soc@0/system-controller@15860000", "phandle")
    restart = {p: cells("/restart", p) for p in ("regmap", "offset", "mask", "value")}
    mode = "/soc@0/system-controller@15860000/reboot-mode"
    modes = {p: cells(mode, p) for p in ("offset", "mode-normal", "mode-recovery", "mode-download")}
    need(restart == {"regmap": pmu, "offset": [0x3a00], "mask": [2], "value": [2]} and
         modes == {"offset": [0x80c], "mode-normal": [0x12345670], "mode-recovery": [0x12345674], "mode-download": [0x12345671]},
         "restarts go through the registers and values of Samsung's kernel", f"restart: {restart}, {modes}")
    apm, sram, box = "/firmware/power-management", "/soc@0/sram@2039000", "/soc@0/mailbox@15900000"
    known = {"shmem": cells(sram, "phandle"), "mboxes": cells(box, "phandle"), "memory": [0x2039000, 0x30000], "mailbox": [0x15900000, 0x1000],
             "ztos,acpm-channel": [0], "ztos,fvmap": [0x29000]}
    there = {"shmem": cells(apm, "shmem"), "mboxes": cells(apm, "mboxes"), "memory": cells(sram, "reg"), "mailbox": cells(box, "reg"),
             **{p: cells(f"{apm}/dvfs", p) for p in ("ztos,acpm-channel", "ztos,fvmap")}}
    need(there == known and "compatible" not in sh("fdtget", "-p", str(DTB), sram).split(),
         "the power firmware's memory and mailbox are where this phone has them", f"power firmware: {there}")
    there = {n: cells(f"{apm}/{n}", "ztos,acpm-channel") for n in sh("fdtget", "-l", str(DTB), apm).split()}
    need(there == {"dvfs": [0], "memory-speed": [0], "power-chip": [2]}, "three drivers may ask it for something, each on its channel",
         f"what may talk to the firmware: {there}")
    there = {p: cells(f"{apm}/memory-speed", p) for p in ("ztos,fvmap", "ztos,clocks")}
    need(there == {"ztos,fvmap": [0x29000], "ztos,clocks": [0x1a240000]}, "the memory's speed is read in the central clock block", f"memory: {there}")
    cpus = {cells(f"/cpus/{c}", "phandle")[0]: int(c[4:], 16) for c in sh("fdtget", "-l", str(DTB), "/cpus").split() if c.startswith("cpu@")}
    groups = {g: ([cpus[p] for p in cells(f"{apm}/dvfs/{g}", "cpus")],
                  {p: cells(f"{apm}/dvfs/{g}", p)[0] for p in sh("fdtget", "-p", str(DTB), f"{apm}/dvfs/{g}").split() if p != "cpus"})
              for g in sh("fdtget", "-l", str(DTB), f"{apm}/dvfs").split()}
    need(groups == {"small": ([0, 1, 2, 3], {"ztos,pll": 0x1d020160, "ztos,pll-mux": 0x1d021008, "ztos,pll-alt": 0x1d020100}),
                    "middle": ([4, 5], {"ztos,pll": 0x1d030120}), "big": ([0x100, 0x101], {"ztos,pll": 0x1d120120})},
         "each group of cores is read at its own PLL", f"groups of cores: {groups}")
    gpu, screen = "/soc@0/gpu@18500000", "/soc@0/display@19030000"
    there = {"power": cells(gpu, "samsung,pmu-syscon"), "chip": cells(gpu, "reg"), "interrupts": cells(gpu, "interrupts"), "screen": cells(screen, "reg")}
    need(there == {"power": pmu + [0x2104], "chip": [0x18500000, 0x5000], "interrupts": [0, 288, 4, 0, 287, 4, 0, 289, 4],
                   "screen": [0x19030000, 0x10000, 0x19070000, 0x7000, 0x19080000, 0x100]},
         "graphics chip and screen are where this phone has them, and the chip's power can be asked for", f"graphics: {there}")
    link, serial = "/soc@0/pcie@13ed0000", "/soc@0/usi@108400c0/serial@10840000"
    pins = {int(sh("fdtget", "-t", "x", "-d", "0", str(DTB), f"/soc@0/{c}/{n}", "phandle"), 16): n.split("-")[0]
            for c in ("pinctrl@15850000", "pinctrl@10430000", "pinctrl@15c30000")
            for n in sh("fdtget", "-l", str(DTB), f"/soc@0/{c}").split() if n.endswith("-gpio-bank")}
    pin = lambda p: [f"{pins.get(a)}-{b}" for a, b, *_ in [cells(f"{serial}/bluetooth", p)]]
    there = {"wifi": cells(link, "reg"), "interrupt": cells(link, "interrupts"), "power": cells(link, "samsung,pmu-syscon"),
             "bluetooth": cells(serial, "reg"), "on": pin("shutdown-gpios"), "wake": pin("device-wakeup-gpios"),
             "wakes": [pins.get(cells(f"{serial}/bluetooth", "interrupt-parent")[0]), *cells(f"{serial}/bluetooth", "interrupts")]}
    need(there == {"wifi": [0x13ed0000, 0x1000, 0x13ef0000, 0x1000, 0x13ee0000, 0x1fc, 0x13f00000, 0x1000, 0x14ffe000, 0x2000],
                   "interrupt": [0, 253, 4], "power": pmu, "bluetooth": [0x10840000, 0xc0], "on": ["gpm8-0"], "wake": ["gpg2-0"],
                   "wakes": ["gpa2", 3, 1]},
         "the radio chip's two links and Bluetooth's pins are where this phone has them", f"radio chip: {there}")
    lands = [p for p in sh("fdtget", "-p", str(DTB), f"{link}/pcie@0,0/wifi@0,0").split() if p.startswith("brcm,ccode")]
    need(lands == ["brcm,ccode-map-trivial"], "Wi-Fi is told the country as this chip understands it", f"countries: {lands}")
cfg = (KOUT / ".config").read_text()
foreign = re.findall(r"^CONFIG_(\w*CPUFREQ\w*)=[ym]$", cfg, re.M)
need(("\nCONFIG_CPU_FREQ=y\n" in cfg) == args.ztos and not foreign, "the processor's speed can be set, by this port's driver only"
     if args.ztos else "nothing can change the processor's speed", f"CPU_FREQ or another driver for it: {foreign}")
found = [s for s in re.findall(r"^CONFIG_(\w+)=[ym]$", cfg, re.M) if re.fullmatch("|".join(STORAGE + POWER_CHIPS), s)]
if args.storage:
    lacks = [s for s in UFS + ("SCSI_UFSHCD_READ_ONLY", "UEVENT_HELPER", "IKCONFIG_PROC") if f"\nCONFIG_{s}=y\n" not in cfg]
    need(not lacks, "the storage drivers and the read-only guard are switched on", f"switched off: {lacks}")
    need(b"read-only: refused SCSI command" in image and b"read-only: refused setting" in image,
         "the guard is in the compiled kernel", "the guard is not in the compiled kernel")
    found = [s for s in found if s not in UFS]
    need(not found, "no other storage driver, no raw access to it, no power chip driver", f"built in: {found}")
else:
    need(not found, "no storage or power chip driver in the kernel", f"built in: {found}")
window = "\nCONFIG_SCSI_UFSHCD_WRITE_WINDOW=y\n" in cfg
need(window == args.ztos == (b"may be written, nothing else" in image), "it can write to the one partition named to it, once"
     if args.ztos else "it cannot write to the storage", f"write window in the settings: {window}")
cmdline = re.search(r'^CONFIG_CMDLINE="(.*)"$', cfg, re.M).group(1)
words = cmdline.split()
need("CONFIG_CMDLINE_FORCE=y" in cfg and f"zboot.wdt={'ztos' if args.ztos else 'pet'}" in words and "zboot.muic=usb" in words and "zboot.chg" not in cmdline and
     (args.ztos or "maxcpus=1" in words) and ("zboot.rescue=1" in words) != args.ztos,
     ("starts the system, on all cores" if args.ztos else "rescue shell only") + ", whatever S-Boot passes", f"command line: {cmdline}")

# --- the startup files, as packed inside the kernel ---------------------------------
archive = (KOUT / "usr/initramfs_inc_data").read_bytes()
need(len(archive) > 4096 and archive in image, "the startup files are inside the kernel", "the kernel does not carry the startup files")
packed = {p: v for p, v in cpio(gzip.decompress(archive)).items() if v[0] & 0o170000 == 0o100000}
src = dict(re.findall(r"^file (\S+) (\S+) ", (args.work / "initramfs/list").read_text(), re.M))
want = {"/init", "/bin/busybox", "/bin/zthermal", "/bin/ztemp", "/etc/zboot/early", "/etc/zboot/pre-usb",
        "/lib/modules/zboot/order", "/lib/modules/zboot/i2c-exynos5.ko", "/lib/modules/zboot/dwc3.ko",
        "/lib/modules/zboot/dwc3-exynos.ko", "/lib/modules/zboot/phy-exynos5-usbdrd.ko"}
programs = ["/init", "/bin/busybox", "/bin/zthermal"]
ours = [("/etc/zboot/wdt-pet" if args.ztos else "/etc/zboot/early", "wdt-pet.sh"), ("/etc/zboot/pre-usb-common" if args.touch else "/etc/zboot/pre-usb", "pre-usb.sh")]
if args.storage:
    want |= {"/bin/zufs", "/lib/modules/zboot/ufs-exynos9820.ko"}
    programs.append("/bin/zufs")
    ours.append(("/bin/zufs", "zufs.sh"))
if args.touch:
    tools = ["/bin/zpower", "/bin/ztouch", "/bin/ztouchtest"]
    want |= {"/etc/zboot/pre-usb-common", *tools}
    programs += tools
    ours += [("/etc/zboot/pre-usb", "pre-usb-touch.sh"), ("/bin/zpower", "zpower.sh"), ("/bin/ztouch", "ztouch.sh")]
if args.ztos:
    ours += [("/etc/zboot/early", "early-ztos.sh"), ("/etc/zboot/pre-root", "pre-root.sh"), ("/etc/zboot/pre-switch", "pre-switch.sh")]
    want |= {"/etc/zboot/wdt-pet", "/etc/zboot/pre-root", "/etc/zboot/pre-switch"}
    want |= {f"/lib/modules/zboot/speed/{m}.ko" for m in ("exynos-mailbox", "acpm-protocol", "f62_cpufreq")}
    want |= {"/lib/modules/zboot/memory/f62_memory.ko", "/lib/modules/zboot/rest/f62_rest.ko", "/lib/modules/zboot/battery/f62_battery.ko", "/lib/modules/zboot/clock/f62_powerchip.ko"}
    want |= {f"/lib/modules/zboot/graphics/{m}.ko" for m in ("gpu-sched", "panfrost", "drm_dma_helper", "f62_display")}
    want |= {f"/lib/modules/zboot/wifi/{m}.ko" for m in ("pcie-exynos9820", "cfg80211", "brcmutil", "brcmfmac", "brcmfmac-wcc")}
    want |= {f"/lib/modules/zboot/bluetooth/{m}.ko" for m in ("exynos-usi", "samsung_tty", "bluetooth", "rfcomm", "bnep", "btbcm", "hci_uart")}
need(set(packed) == want == set(src), f"{len(want)} startup files", f"startup files differ: {sorted((set(packed) ^ want) | (set(src) ^ want))}")
old = [p for p in sorted(want) if packed[p][1] != Path(src[p]).read_bytes()]
need(not old, "each is the current one", f"the kernel carries an older {old}")
need(all(packed[p][0] & 0o111 for p in programs), "the programs may be run", "a program is not marked as one")
for inside, name in ours:
    need(packed[inside][1] == (args.port / "initramfs" / name).read_bytes(), f"{inside} is this port's {name}",
         f"{inside} is not this port's {name}")
if args.storage:
    early = [p for p, (_, body) in sorted(packed.items()) if p not in ("/bin/busybox", "/bin/zufs") and not p.endswith(".ko")
             and re.search(rb"zufs|ufs-exynos9820|write_window|setrw", body)]
    boots = ["/etc/zboot/pre-root", "/etc/zboot/pre-switch"] if args.ztos else []
    need(early == boots, f"only {boots[0]} starts the storage" if args.ztos else "nothing starts the storage by itself",
         f"{sorted(set(early) ^ set(boots))} would start the storage")
if args.touch:
    early = [p for p, (_, body) in sorted(packed.items()) if p not in ("/bin/busybox", *tools) and re.search(rb"ztouch|zpower", body)]
    boots = ["/etc/zboot/pre-root"] if args.ztos else []
    need(early == boots, f"only {boots[0]} starts the touchscreen" if args.ztos else
         "nothing starts the touchscreen or switches its supplies by itself", f"{early} would start the touchscreen")
if args.ztos:
    early = [p for p, (_, body) in sorted(packed.items()) if p != "/bin/busybox" and not p.endswith(".ko")
             and re.search(rb"zboot/(speed|memory|rest|battery|clock|graphics|wifi|bluetooth|\$m/)|zboot\.(speed|memory|rest|battery|clock|graphics|wifi|bluetooth|\$m)|"
                           rb"exynos-mailbox|acpm-protocol|f62_cpufreq|f62_memory|f62_rest|f62_battery|f62_powerchip|gpu-sched|panfrost|drm_dma_helper|f62_display|"
                           rb"pcie-exynos9820|cfg80211|brcm|exynos-usi|samsung_tty|hci_uart", body)]
    need(early == ["/etc/zboot/pre-switch"] and b"insmod" not in packed[early[0]][1],
         "the drivers for speed, memory, resting parts, battery, clock, graphics, Wi-Fi and Bluetooth are only handed to the system, not loaded", f"{early} would load them")
release = (KOUT / "include/config/kernel.release").read_text().strip()
for m in sorted(p for p in want if p.endswith(".ko")):
    vm = re.search(rb"\0vermagic=([^\0]*)\0", packed[m][1]).group(1).decode()
    need(vm.split()[0] == release, f"{Path(m).name} is for {release}", f"{m} is for {vm}")
bb = packed["/bin/busybox"][1]
for p in ["/bin/busybox"] + (["/bin/ztouchtest"] if args.touch else []):
    exe = packed[p][1]
    need(exe[:5] == b"\x7fELF\x02" and struct.unpack_from("<H", exe, 18)[0] == 183, f"{Path(p).name} is an arm64 program",
         f"{Path(p).name} is not arm64")
calls = set(APPLETS + ZUFS_APPLETS * args.storage + ZTOUCH_APPLETS * args.touch + ZTOS_APPLETS * args.ztos)
lacks = sorted(calls - set(applets(bb)))
need(not lacks, f"busybox has the {len(calls)} commands the scripts use", f"busybox lacks {' '.join(lacks)}")
print("CHECK_OK")
