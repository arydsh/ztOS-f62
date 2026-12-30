#!/usr/bin/env python3
"""Put a new kernel into a copy of the phone's own boot.img (Android header v2).

  mkboot-v2.py --ref <the phone's boot.img> --kernel <file> -o <out.img>
  mkboot-v2.py --show <boot.img>

The Galaxy F62's boot.img is header v2 with the device trees inside, so the
Galaxy S10 port's mkboot-v1.py does not fit it. Here everything but the kernel
stays what the phone already boots: the addresses, the command line, the
ramdisk and the device trees S-Boot picks from. The id is the SHA-1 mkbootimg
writes; the S10 5G port found that S-Boot checks it.

The reference's own id is recomputed first, so a file this script does not
read correctly is refused before anything is written. Nothing is signed: no
AVB footer, no SEANDROIDENFORCE trailer. An unlocked bootloader starts it with
its warning.
"""
import argparse
import hashlib
import struct
import sys
from pathlib import Path

FMT = "<8s10I16s512s32s1024sIQIIQ"	# boot_img_hdr_v2, 1660 bytes
HEADER_SIZE = struct.calcsize(FMT)
FIELDS = ("magic", "kernel_size", "kernel_addr", "ramdisk_size", "ramdisk_addr",
          "second_size", "second_addr", "tags_addr", "page_size", "header_version",
          "os_version", "name", "cmdline", "id", "extra_cmdline",
          "recovery_dtbo_size", "recovery_dtbo_offset", "header_size",
          "dtb_size", "dtb_addr")
PARTS = ("kernel", "ramdisk", "second", "recovery_dtbo", "dtb")	# order in the file


def die(msg):
    sys.exit(f"mkboot-v2: {msg}")


def image_id(parts):
    sha = hashlib.sha1()
    for name in PARTS:
        sha.update(parts[name])
        sha.update(struct.pack("<I", len(parts[name])))
    return sha.digest().ljust(32, b"\0")


def pages(size, page):
    return (size + page - 1) // page * page


def parse(data, what):
    """Header fields and parts of a v2 image whose id matches its content."""
    if len(data) < HEADER_SIZE or data[:8] != b"ANDROID!":
        die(f"{what} is not an Android boot image")
    h = dict(zip(FIELDS, struct.unpack_from(FMT, data)))
    if h["header_version"] != 2 or h["header_size"] != HEADER_SIZE:
        die(f"{what} has header version {h['header_version']}, not 2")
    page = h["page_size"]
    if page not in (2048, 4096, 8192, 16384):
        die(f"{what} has an odd page size: {page}")
    parts, off = {}, pages(HEADER_SIZE, page)
    for name in PARTS:
        size = h[f"{name}_size"]
        if off + size > len(data):
            die(f"{what} is cut short in its {name}")
        if name == "recovery_dtbo" and size and h["recovery_dtbo_offset"] != off:
            die(f"{what}: recovery_dtbo is not where the header says")
        parts[name] = data[off:off + size]
        off += pages(size, page)
    if image_id(parts) != h["id"]:
        die(f"{what}: the id in the header does not match the content")
    return h, parts


def build(h, parts):
    h, page = dict(h), h["page_size"]
    off = pages(HEADER_SIZE, page)
    for name in PARTS:
        h[f"{name}_size"] = len(parts[name])
        if name == "recovery_dtbo":
            h["recovery_dtbo_offset"] = off if parts[name] else 0
        off += pages(len(parts[name]), page)
    h["id"] = image_id(parts)
    out = struct.pack(FMT, *(h[f] for f in FIELDS)).ljust(pages(HEADER_SIZE, page), b"\0")
    for name in PARTS:
        out += parts[name].ljust(pages(len(parts[name]), page), b"\0")
    return out


def show(h, parts):
    text = lambda b: b.split(b"\0")[0].decode("ascii", "replace")
    print(f"page size {h['page_size']}, header {h['header_size']} bytes, os_version {h['os_version']:#010x}, "
          f"name '{text(h['name'])}'")
    print(f"addresses: kernel {h['kernel_addr']:#x}, ramdisk {h['ramdisk_addr']:#x}, "
          f"tags {h['tags_addr']:#x}, dtb {h['dtb_addr']:#x}")
    print("sizes: " + ", ".join(f"{n} {len(parts[n])}" for n in PARTS))
    print(f"cmdline: {text(h['cmdline'])}{text(h['extra_cmdline'])}")
    print(f"id: {h['id'][:20].hex()}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--show", metavar="IMG")
    ap.add_argument("--ref")
    ap.add_argument("--kernel")
    ap.add_argument("-o", "--out")
    a = ap.parse_args()
    if a.show:
        show(*parse(Path(a.show).read_bytes(), a.show))
        return
    if not (a.ref and a.kernel and a.out):
        ap.error("--ref, --kernel and -o are needed")
    ref = Path(a.ref).read_bytes()
    h, parts = parse(ref, a.ref)
    # rebuilding the reference from its own parts must give the same bytes
    if (same := build(h, parts)) != ref[:len(same)]:
        die(f"{a.ref} does not come out the same when rebuilt")
    if not parts["dtb"]:
        die(f"{a.ref} has no device tree inside")
    parts["kernel"] = Path(a.kernel).read_bytes()
    out = build(h, parts)
    parse(out, a.out)
    Path(a.out).write_bytes(out)
    print(f"mkboot-v2: {a.out}: {len(out)} bytes, kernel {len(parts['kernel'])}, "
          f"ramdisk and device trees unchanged ({len(parts['ramdisk'])} and {len(parts['dtb'])} bytes)")


if __name__ == "__main__":
    main()
