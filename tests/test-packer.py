#!/usr/bin/env python3
"""Test scripts/mkboot-v2.py on a made-up boot.img laid out like the F62's.

  test-packer.py [--keep sample.img]

The sample is written field by field at the offsets of AOSP's bootimg.h, on
purpose without the packer's own code. It is not bootable.
"""
import hashlib
import random
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

PACKER = Path(__file__).resolve().parent.parent / "scripts/mkboot-v2.py"
PAGE = 2048
PARTITION = 61865984
OFF = dict(kernel_size=8, kernel_addr=12, ramdisk_size=16, ramdisk_addr=20, second_size=24, second_addr=28,
           tags_addr=32, page_size=36, header_version=40, os_version=44, name=48, cmdline=64, id=576,
           extra_cmdline=608, recovery_dtbo_size=1632, recovery_dtbo_offset=1636, header_size=1644,
           dtb_size=1648, dtb_addr=1652)


def sample(kernel, ramdisk, dtb):
    hdr = bytearray(PAGE)
    hdr[0:8] = b"ANDROID!"
    put = lambda f, v: struct.pack_into("<I", hdr, OFF[f], v)
    for f, v in (("kernel_size", len(kernel)), ("kernel_addr", 0x10008000), ("ramdisk_size", len(ramdisk)),
                 ("ramdisk_addr", 0x11000000), ("second_addr", 0x10f00000), ("tags_addr", 0x10000100),
                 ("page_size", PAGE), ("header_version", 2), ("os_version", 0x200001ab), ("header_size", 1660),
                 ("dtb_size", len(dtb))):
        put(f, v)
    struct.pack_into("<Q", hdr, OFF["dtb_addr"], 0x11f00000)
    line = b"androidboot.boot_devices=13d60000.ufs"
    hdr[OFF["cmdline"]:OFF["cmdline"] + len(line)] = line
    sha = hashlib.sha1()
    for part in (kernel, ramdisk, b"", b"", dtb):
        sha.update(part + struct.pack("<I", len(part)))
    hdr[OFF["id"]:OFF["id"] + 20] = sha.digest()
    out = bytes(hdr)
    for part in (kernel, ramdisk, dtb):
        out += part + b"\0" * (-len(part) % PAGE)
    # what avbtool leaves after the payload, up to the end of the partition
    return out + b"AVB0" + b"\0" * (PARTITION - len(out) - 4 - 64) + b"AVBf" + b"\0" * 60


def run(*args):
    r = subprocess.run([sys.executable, "-I", str(PACKER), *map(str, args)], capture_output=True, text=True)
    return r.returncode, (r.stdout + r.stderr).strip()


def check(cond, what, detail=""):
    print(("ok     " if cond else "FAIL   ") + what + ("" if cond else f": {detail}"))
    if not cond:
        sys.exit(1)


rnd = random.Random(62)
kernel, ramdisk = rnd.randbytes(30_000_001), rnd.randbytes(1_600_003)
dtb = bytes.fromhex("d7b7ab1e") + rnd.randbytes(400_001)	# a DT table, as LineageOS packs it
new = rnd.randbytes(20_000_007)
img = sample(kernel, ramdisk, dtb)
with tempfile.TemporaryDirectory() as t:
    t = Path(t)
    (t / "ref.img").write_bytes(img)
    (t / "kernel").write_bytes(kernel)
    (t / "new").write_bytes(new)

    rc, out = run("--show", t / "ref.img")
    check(rc == 0 and "dtb 400005" in out and "tags 0x10000100" in out, "reads the sample", out)
    rc, out = run("--ref", t / "ref.img", "--kernel", t / "kernel", "-o", t / "same.img")
    same = (t / "same.img").read_bytes()
    check(rc == 0 and same == img[:len(same)], "same kernel in: same image out, byte for byte", out)

    rc, out = run("--ref", t / "ref.img", "--kernel", t / "new", "-o", t / "out.img")
    got = (t / "out.img").read_bytes()
    check(rc == 0 and got == sample(new, ramdisk, dtb)[:len(got)], "new kernel in: exactly the expected image", out)

    for name, at, what in (("id", OFF["id"], "a wrong id"), ("ramdisk", PAGE + 30_001_152 + 9, "a changed ramdisk"),
                           ("version", OFF["header_version"], "another header version")):
        broken = bytearray(img)
        broken[at] ^= 1
        (t / f"{name}.img").write_bytes(broken)
        rc, out = run("--ref", t / f"{name}.img", "--kernel", t / "new", "-o", t / "no.img")
        check(rc != 0 and not (t / "no.img").exists(), f"refuses {what}", out)
    (t / "short.img").write_bytes(img[:20_000_000])
    rc, out = run("--ref", t / "short.img", "--kernel", t / "new", "-o", t / "no.img")
    check(rc != 0 and "cut short" in out and not (t / "no.img").exists(), "refuses an incomplete file", out)

if len(sys.argv) == 3 and sys.argv[1] == "--keep":
    Path(sys.argv[2]).write_bytes(img)
print("PACKER_OK")
