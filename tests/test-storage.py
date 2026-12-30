#!/usr/bin/env python3
"""Try to change an emulated UFS chip through the F62's kernels.

  test-storage.py --base ~/ztos-f62 --port <this port> --out <folder> [--build] [--only <kernel>]

QEMU can imitate a UFS chip, on a PCI host controller. This starts the storage
kernel with that host's driver in place of the F62's, runs the same /bin/zufs as
the phone, and then tries to write: through the disks, their partitions and a
file system, and with raw commands. The chip must be byte for byte the same
afterwards, and QEMU's own record of what reached it must show only commands
that change nothing.

The same is done with a control kernel built without the guard. There the writes
have to get through, or the test would not notice a broken guard.

The third is the kernel of the image that starts ztOS ("window"). The image's own
/etc/zboot/pre-root opens the partition userdata for writing. That has to work like
any disk, while everything around it stays as it was, byte for byte.

It says nothing about the F62's own storage controller. --build makes the kernels
(after build-boot-f62.sh --storage kernel and --ztos kernel); needed again whenever
one of those changes. test-system.py starts the third one too.
"""
import argparse
import hashlib
import os
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ap = argparse.ArgumentParser()
for a in ("base", "port", "out"):
    ap.add_argument(f"--{a}", required=True, type=Path)
ap.add_argument("--build", action="store_true")
ap.add_argument("--only", choices=("guard", "control", "window"), action="append")
ap.add_argument("--seconds", type=int, default=90, help="give up after this long")
args = ap.parse_args()
base, port, out = args.base.resolve(), args.port.resolve(), args.out.resolve()
SRC = base / "build/linux-7.3.7"
EMU = base / "build/storage/emulator-kernels"
QEMU = base / "qemu/root/usr"
KINDS = args.only or ("guard", "control", "window")

# ufshcd_ro_allows_cdb() in kernel/ufs-read-only.patch, by number
HARMLESS = {0x00: "test unit ready", 0x03: "request sense", 0x08: "read(6)", 0x12: "inquiry", 0x1A: "mode sense(6)",
            0x1B: "start stop unit", 0x25: "read capacity(10)", 0x28: "read(10)", 0x35: "synchronize cache",
            0x5A: "mode sense(10)", 0x88: "read(16)", 0x9E: "read capacity(16)", 0xA0: "report luns"}
RAW = ("write6 write10 write12 write16 write_verify10 write_same10 write_same16 unmap format_unit write_buffer "
       "mode_select10 security_out send_diagnostic").split()

BRCM = "drivers/net/wireless/broadcom/brcm80211"
# what test-system.py loads besides
MODULES = f"""drivers/phy/samsung/phy-exynos5-usbdrd.ko drivers/usb/dwc3/dwc3.ko drivers/usb/dwc3/dwc3-exynos.ko
drivers/mailbox/exynos-mailbox.ko drivers/firmware/samsung/acpm-protocol.ko
drivers/gpu/drm/scheduler/gpu-sched.ko drivers/gpu/drm/panfrost/panfrost.ko drivers/gpu/drm/drm_dma_helper.ko
net/wireless/cfg80211.ko net/mac80211/mac80211.ko {BRCM}/brcmutil/brcmutil.ko {BRCM}/brcmfmac/brcmfmac.ko {BRCM}/brcmfmac/wcc/brcmfmac-wcc.ko
drivers/soc/samsung/exynos-usi.ko drivers/tty/serial/samsung_tty.ko net/bluetooth/bluetooth.ko net/bluetooth/rfcomm/rfcomm.ko
net/bluetooth/bnep/bnep.ko drivers/bluetooth/btbcm.ko drivers/bluetooth/hci_uart.ko""".split()


def run(*cmd, **kw):
    r = subprocess.run([str(c) for c in cmd], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **kw)
    if r.returncode:
        sys.exit(f"test-storage: {' '.join(map(str, cmd))[:200]}\n{r.stdout[-3000:]}")
    return r.stdout


def build():
    env = dict(os.environ, ARCH="arm64", CROSS_COMPILE="aarch64-linux-gnu-", LC_ALL="C")
    for kind in KINDS:
        window = kind == "window"
        kout = EMU / ("out-window" if window else "out")
        kout.mkdir(parents=True, exist_ok=True)
        make = ["nice", "-n", "10", "make", "-C", SRC, f"O={kout}", "-j", os.environ.get("JOBS", "20")]
        shutil.copy(base / f"build/{'ztos-boot' if window else 'storage'}/linux-7.3.7/out-f62/.config", kout / ".config")
        # what the emulated phone of test-system.py has in place of the F62's: a touchscreen, a
        # network card, and a USB port whose other end is in the same machine
        more = ["VIRTIO_MENU", "VIRTIO_PCI", "VIRTIO_INPUT", "VIRTIO_NET", "USB_DUMMY_HCD", "USB_NET_DRIVERS", "USB_USBNET",
                "USB_NET_CDC_NCM", "CRYPTO_ARC4"] if window else []	# the last one only for the next line
        radios = ["MAC80211"] if window else []	# for Linux's simulated radios, a module like the rest of Wi-Fi
        run(SRC / "scripts/config", "--file", kout / ".config", "-e", "PCI", "-e", "PCI_HOST_GENERIC",
            "-m", "SCSI_UFSHCD_PCI", "-d", "CMDLINE_FORCE", "--set-str", "CMDLINE", "", "-d", "INITRAMFS_FORCE",
            "--set-str", "INITRAMFS_SOURCE", "", *(["-d", "SCSI_UFSHCD_READ_ONLY"] if kind == "control" else []),
            *(x for s in more for x in ("-e", s)), *(x for s in radios for x in ("-m", s)))
        run(*make, "olddefconfig", env=env)
        conf = (kout / ".config").read_text()
        for s in ["PCI=y", "PCI_HOST_GENERIC=y", "SCSI_UFSHCD_PCI=m", "SCSI_UFSHCD=y"] + [f"{s}=y" for s in more] + [f"{s}=m" for s in radios]:
            if f"\nCONFIG_{s}\n" not in conf:
                sys.exit(f"test-storage: the emulator's kernel lacks {s}")
        if ("\nCONFIG_SCSI_UFSHCD_READ_ONLY=y\n" in conf) != (kind != "control") or \
           ("\nCONFIG_SCSI_UFSHCD_WRITE_WINDOW=y\n" in conf) != window:
            sys.exit(f"test-storage: the guard is not as it should be in the {kind} kernel")
        t = time.time()
        run(*make, "Image", env=env)
        # all at once: what a module offers to others is only known from the last call
        run(*make, "drivers/ufs/host/ufshcd-pci.ko", *(MODULES if window else []), env=env)
        d = EMU / kind
        d.mkdir(exist_ok=True)
        shutil.copy(kout / "arch/arm64/boot/Image", d)
        shutil.copy(kout / "drivers/ufs/host/ufshcd-pci.ko", d)
        shutil.copy(kout / "usr/gen_init_cpio", EMU)
        print(f"built  the {kind} kernel in {time.time() - t:.0f} s")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def disks(d, label):
    """a disk laid out like the phone's (4096-byte blocks, named partitions) and a bare one"""
    part = {"boot": hashlib.shake_256(b"boot").digest(4 << 20)}
    for name, size in (("efs", 8), ("userdata", 32)):
        f = d / f"{name}.ext4"
        f.write_bytes(bytes(size << 20))
        (d / "files").mkdir(exist_ok=True)
        (d / "files/hello").write_text(f"a file on {name}\n")
        run("mkfs.ext4", "-q", "-b", "4096", "-L", label if name == "userdata" else name, "-d", d / "files", f)
        part[name] = f.read_bytes()
        f.unlink()
    shutil.rmtree(d / "files")
    lu0 = d / "lu0.img"
    lu0.write_bytes(bytes(48 << 20))
    script, at, offsets = "label: gpt\n", 256, {}
    for name, data in part.items():
        script += f"start={at}, size={len(data) // 4096}, name={name}\n"
        offsets[name] = at * 4096
        at += len(data) // 4096
    run("sfdisk", "-q", "--sector-size", "4096", lu0, input=script)
    with open(lu0, "r+b") as f:
        for name, data in part.items():
            f.seek(offsets[name])
            f.write(data)
    (d / "lu1.img").write_bytes(hashlib.shake_256(b"second").digest(4 << 20))
    return part


def start(kind):
    d = out / kind
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True)
    part = disks(d, "ZR_ARCH" if kind == "window" else "userdata")
    run("aarch64-linux-gnu-gcc", "-O2", "-Wall", "-static", "-o", d / "storage-attack", port / "tests/storage-attack.c")
    # copies, because the list below cannot name a path with a space in it
    init = (port / "tests/storage-init.sh").read_text()
    if kind == "window":	# the same beginning, up to the phone's registers
        init = re.match(r".*?^devmem\(\) \{.*?^\}\n", init, re.S | re.M)[0] + (port / "tests/window-init.sh").read_text()
    (d / "init").write_text(init)
    shutil.copy(port / "initramfs/pre-root.sh", d / "pre-root")
    shutil.copy(port / "initramfs/zufs.sh", d / "zufs")
    (d / "list").write_text(f"""dir /bin 0755 0 0
dir /dev 0755 0 0
dir /proc 0755 0 0
dir /sys 0755 0 0
dir /run 0755 0 0
dir /lib 0755 0 0
dir /lib/modules 0755 0 0
dir /lib/modules/zboot 0755 0 0
dir /etc 0755 0 0
dir /etc/zboot 0755 0 0
file /etc/zboot/pre-root {d}/pre-root 0644 0 0
nod /dev/console 0600 0 0 c 5 1
nod /dev/null 0666 0 0 c 1 3
file /bin/busybox {base}/build/busybox-arm64 0755 0 0
slink /bin/sh busybox 0777 0 0
file /init {d}/init 0755 0 0
file /bin/zufs {d}/zufs 0755 0 0
file /bin/storage-attack {d}/storage-attack 0755 0 0
file /lib/modules/zboot/ufs-exynos9820.ko {EMU}/{kind}/ufshcd-pci.ko 0644 0 0
""")
    (d / "initrd").write_bytes(subprocess.run([EMU / "gen_init_cpio", d / "list"], check=True, stdout=subprocess.PIPE).stdout)
    before = {f: sha((d / f).read_bytes()) for f in ("lu0.img", "lu1.img")}
    if kind == "window":
        before["lu0.img content"] = (d / "lu0.img").read_bytes()
    cmd = [QEMU / "bin/qemu-system-aarch64", "-L", QEMU / "share/qemu", "-M", "virt,gic-version=2", "-cpu", "cortex-a55",
           "-smp", "1", "-m", "1G", "-nodefaults", "-display", "none", "-no-reboot",
           "-kernel", EMU / kind / "Image", "-initrd", d / "initrd",
           "-append", f"console=ttyAMA0 loglevel=4 panic=1 mode={kind}", "-serial", f"file:{d}/serial.txt",
           "-device", "ufs,serial=test,id=chip",
           "-drive", f"file={d}/lu0.img,format=raw,if=none,id=lu0", "-device", "ufs-lu,drive=lu0,lun=0",
           "-drive", f"file={d}/lu1.img,format=raw,if=none,id=lu1", "-device", "ufs-lu,drive=lu1,lun=1",
           "-trace", "ufs_exec_*", "-D", d / "reached-the-chip.txt"]
    p = subprocess.Popen([str(c) for c in cmd], stdout=open(d / "qemu.txt", "w"), stderr=subprocess.STDOUT,
                         env=dict(os.environ, LD_LIBRARY_PATH=str(QEMU / "lib/x86_64-linux-gnu")))
    return d, part, before, p


failed = False


def check(cond, what, detail=""):
    global failed
    print(("ok     " if cond else "FAIL   ") + what + ("" if cond else f": {detail}"))
    failed |= not cond


def judge(kind, d, part, before):
    guard = kind == "guard"
    text = (d / "serial.txt").read_text(errors="replace").replace("\r", "")
    trace = (d / "reached-the-chip.txt").read_text()
    res = {m[0]: (int(m[1]), m[2]) for m in re.findall(r"^RESULT (\w+) (\d+) ?(.*)$", text, re.M)}
    raw = dict(re.findall(r"^SG (\w+) (\w+)", text, re.M))
    print(f"--- {kind} kernel")
    if "\nEND\n" not in text:
        return check(False, "the test ran to its end", text[-1500:] + (d / "qemu.txt").read_text()[-500:])
    faults = re.search(r"^FAULTS (\d+)", text, re.M)[1]
    check(faults == "0", "no kernel fault", faults)

    code, more = res["zufs_clock_off"]
    check(code == 1 and "loaded=0" in more and "clock gate" in text, "zufs loads nothing while a clock is off", (code, more))
    listed = re.search(r"PARTS\n(.*?)PARTS_END", text, re.S)[1].split("\n")
    rows = [tuple(r.split()) for r in listed if r]
    names = {(r[0], r[1]) for r in rows}
    a, b = re.search(r"^DISKS (\w*) (\w*)", text, re.M).groups()	# with the partitions, and without
    check({a, b} == {"sda", "sdb"} and len(rows) == 5 and names == {(a, "-"), (a + "1", "boot"), (a + "2", "efs"), (a + "3", "userdata"), (b, "-")},
          "both disks and all partitions are found, by name", rows)
    sums = re.findall(r"^SUM (\w+) boot (\w+)$", text, re.M)
    check(sums == [(sha(part["boot"]), "all"), (sha(part["boot"][:1 << 20]), "1048576")], "what is read is what is on the disk", sums)

    if guard:
        check(res["zufs"][0] == 0, "zufs starts the storage", res["zufs"])
        marked = int(re.search(r"^MARKED (\d+)", text, re.M)[1])
        check(marked == 5, "each was marked read-only by the kernel's call as it appeared", marked)
        check(res["zufs_check"][0] == 0 and all(r[-1] == "ro=1" for r in rows), "all are read-only", rows)
        check(res["flagged_write"][0] != 0, "a write to a marked disk fails", res["flagged_write"])
    else:
        check(res["zufs"][0] == 1 and "no read-only guard" in text, "zufs refuses a kernel without the guard", res["zufs"])

    check(res["writable_again"][0] == 0, "then the marks are taken away" if guard else "nothing is marked", res["writable_again"])
    for t in ("write_disk", "write_partition", "write_second_disk", "discard", "write_files"):
        check((res[t][0] != 0) == guard, f"{t}: {'refused' if guard else 'goes through'}", res[t])
    check(raw.get("read10") == raw.get("inquiry") == "accepted", "raw reads work", raw)
    if guard:
        wrong = {t: raw.get(t) for t in RAW if raw.get(t) != "refused"}
        check(not wrong, f"all {len(RAW)} raw commands that could change something are refused", wrong)
    else:
        check(raw.get("write10") == raw.get("write16") == "accepted", "raw writes go through", raw)

    reached = {int(x, 16) for x in re.findall(r"ufs_exec_scsi_cmd .*opcode (0x[0-9a-f]+)", trace)}
    settings = sorted(int(x, 16) for x in re.findall(r"ufs_exec_query_cmd .*opcode (0x[0-9a-f]+)", trace))
    others = {hex(x) for x in reached if x not in HARMLESS}
    refused = re.search(r"^REFUSED_SETTINGS (.*)$", text, re.M)[1]
    check(0x28 in reached and settings, "QEMU recorded what reached the chip", trace[-300:])
    if guard:
        check(not others, "it got: " + ", ".join(HARMLESS[x] for x in sorted(reached & HARMLESS.keys())), others)
        check("opcode 0x4, idn 0x03" in refused, f"the kernel's own lasting setting was refused too ({refused})", refused)
    else:
        check("0x2a" in others and not refused, f"among them writes: {sorted(others)}", others)
    after = {f: sha((d / f).read_bytes()) for f in before}
    same = {f for f in before if before[f] == after[f]}
    check(same == (set(before) if guard else set()),
          "both disks are byte for byte as before" if guard else "both disks have changed", f"unchanged: {sorted(same)}")


def judge_window(d, part, before):
    text = (d / "serial.txt").read_text(errors="replace").replace("\r", "")
    trace = (d / "reached-the-chip.txt").read_text()
    res = {m[0]: (int(m[1]), m[2]) for m in re.findall(r"^RESULT (\w+) (\d+) ?(.*)$", text, re.M)}
    raw = {}
    for word, name, how in re.findall(r"^SG_(\w+) (\w+) (\w+)", text, re.M):
        raw.setdefault(word, {})[name] = how
    line = lambda word: (re.search(rf"^{word} (.*)$", text, re.M) or ["", ""])[1].strip()
    print("--- window kernel, the one of the image that starts ztOS")
    if "\nEND\n" not in text:
        return check(False, "the test ran to its end", text[-2500:] + (d / "qemu.txt").read_text()[-500:])
    check(line("FAULTS") == "0", "no kernel fault", line("FAULTS"))

    first = 256 + (len(part["boot"]) + len(part["efs"])) // 4096	# see disks()
    size = len(part["userdata"]) // 4096
    want = f"0 {first} {size}"
    check(line("WINDOW_BEFORE") == "none" and res["closed"][0] != 0, "after a start nothing can be written", (line("WINDOW_BEFORE"), res["closed"]))
    check(line("WINDOW_NONSENSE") == "13 none" and "ACCEPTED" not in text, "13 wrong ranges are refused", line("WINDOW_NONSENSE"))
    check(res["zufs"][0] == 0 and res["pre_root"][0] == 0 and line("WINDOW_OPEN") == want, f"pre-root opens userdata: {want}",
          (res["zufs"], res["pre_root"], line("WINDOW_OPEN"), re.findall(r"^(?:LOG|RESCUE) .*$", text, re.M)[-3:]))
    a, b = line("DISKS").split()	# with the partitions, and without
    check(set(line("MARKS").split()) == {f"{a}=0", f"{a}1=1", f"{a}2=1", f"{a}3=0", f"{b}=1"}, "only it and its disk are marked writable", line("MARKS"))
    check(res["again"] == (1, want), "the range cannot be changed afterwards", res["again"])

    for t in ("files", "files_back", "first_block", "last_blocks"):
        check(res[t][0] == 0, f"{t}: works", res[t])
    for t in ("marked_efs", "marked_second_disk", "discard"):
        check(res[t][0] != 0, f"{t}: refused", res[t])
    check(set(line("MARKS_GONE").split()) == {f"{n}=0" for n in (a, a + "1", a + "2", a + "3", b)}, "then all marks are taken away", line("MARKS_GONE"))
    for t in ("efs", "efs_last", "partition_table", "before", "behind", "second_disk"):
        check(res[t][0] != 0, f"{t}: refused", res[t])

    check(all(raw[w].get("read10") == "accepted" for w in ("out", "in")), "raw reads work", raw)
    for w, allowed in (("out", ()), ("in", ("write10", "write16")), ("unit", ())):
        wrong = {t: raw[w].get(t) for t in RAW if raw[w].get(t) != ("accepted" if t in allowed else "refused")}
        check(not wrong, {"out": f"all {len(RAW)} raw commands that change something are refused in front of it",
                          "in": f"in it, plain writes go through and the other {len(RAW) - 2} are refused",
                          "unit": "on the other disk, at the same block numbers, all are refused"}[w], wrong)
    ends = {w: set(raw[w].values()) for w in ("end", "over_end", "behind", "over_begin", "before", "huge", "wrap")}
    check(ends.pop("end") == {"accepted"} and all(v == {"refused"} for v in ends.values()),
          "to the last block and no further, from the first and no earlier", {w: raw[w] for w in ("end", *ends)})
    reached = {int(x, 16) for x in re.findall(r"ufs_exec_scsi_cmd .*opcode (0x[0-9a-f]+)", trace)}
    others = {hex(x) for x in reached if x not in HARMLESS}
    check(others == {"0x2a", "0x8a"}, "of all that changes something, only write(10) and write(16) reached the chip", others)

    new, begin, end = (d / "lu0.img").read_bytes(), first * 4096, (first + size) * 4096
    old = before["lu0.img content"]
    check(new[:begin] == old[:begin] and new[end:] == old[end:], f"the {len(old) - (end - begin):,} bytes around it are as before",
          next((i for i in range(0, len(old), 4096) if not begin <= i < end and new[i:i + 4096] != old[i:i + 4096]), None))
    check(sha((d / "lu1.img").read_bytes()) == before["lu1.img"], "so is the other disk")
    tail = new[end - 8192:end]
    check(tail == b"\x5a" * 8192 and new[begin:end] != old[begin:end], "userdata has changed, up to its last byte", tail[:8])
    fs = d / "userdata.ext4"
    fs.write_bytes(new[begin:end])
    r = subprocess.run(["e2fsck", "-fn", fs], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    check(r.returncode == 0, "and its file system is without fault", r.stdout[-400:])
    fs.unlink()


if args.build:
    build()
if not all((EMU / k / "Image").exists() for k in KINDS):
    sys.exit("test-storage: no kernels yet, use --build")
t0 = time.time()
running = {k: start(k) for k in KINDS}
for k, (d, part, before, p) in running.items():
    try:
        p.wait(max(1, args.seconds - (time.time() - t0)))
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()
        print(f"{k}: stopped after {args.seconds} s")
print(f"ran for {time.time() - t0:.0f} s; results in {out}")
for k, (d, part, before, p) in running.items():
    judge_window(d, part, before) if k == "window" else judge(k, d, part, before)
print("STORAGE_FAILED" if failed else "STORAGE_OK")
sys.exit(failed)
