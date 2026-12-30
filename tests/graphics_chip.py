"""What stands in for the F62's screen and graphics chip, for the two tests that start an
emulated phone with it: run-emulator.py --graphics and test-system.py."""
import os
import shutil
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
LINE = 1088 * 4		# bytes: 1080 pixels, and what the graphics chip needs to make it a multiple of 64


def run(what, *cmd):
    r = subprocess.run(list(map(str, cmd)), stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=dict(os.environ, LC_ALL="C"))
    if r.returncode or "warning:" in r.stdout:
        raise SystemExit(f"{what}: {r.stdout[-3000:]}")


def display(kout, d):
    """the real driver for the screen with display-chip.c inside, for the kernel built in kout"""
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True)
    for f in (HERE / "display-chip.h", HERE / "display-chip.c", HERE.parent / "kernel/display/f62_display.c"):
        shutil.copy(f, d / ("driver.c" if f.name == "f62_display.c" else f.name))
    (d / "with-chip.c").write_text('#include "display-chip.h"\n#include "driver.c"\n')
    (d / "Makefile").write_text("obj-m := f62_display.o\nf62_display-y := with-chip.o display-chip.o\n")
    run("the pretend display", "make", "-C", kout / "source", f"O={kout}", "ARCH=arm64", "CROSS_COMPILE=aarch64-linux-gnu-", f"M={d}", "modules")
    subprocess.run(["aarch64-linux-gnu-strip", "--strip-debug", str(d / "f62_display.ko")], check=True)
    return (d / "f62_display.ko").read_bytes()


def callers(kout, d):
    """memory-callers.c in the place of that driver, for run-emulator.py --memory"""
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True)
    shutil.copy(HERE / "memory-callers.c", d / "f62_display.c")
    (d / "Makefile").write_text("obj-m := f62_display.o\n")
    run("the pretend callers", "make", "-C", kout / "source", f"O={kout}", "ARCH=arm64", "CROSS_COMPILE=aarch64-linux-gnu-", f"M={d}", "modules")
    subprocess.run(["aarch64-linux-gnu-strip", "--strip-debug", str(d / "f62_display.ko")], check=True)
    return (d / "f62_display.ko").read_bytes()


def resting(kout, d):
    """the real driver for the parts that rest, with rest-chip.c inside in the place of the chip"""
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True)
    for f in (HERE / "rest-chip.c", HERE.parent / "kernel/rest/f62_rest.c"):
        shutil.copy(f, d)
    (d / "Makefile").write_text('obj-m := f62_rest.o\nccflags-y := -Werror -DF62_REST_CHIP=\\"rest-chip.c\\"\n')
    run("the pretend chip", "make", "-C", kout / "source", f"O={kout}", "ARCH=arm64", "CROSS_COMPILE=aarch64-linux-gnu-", f"M={d}", "modules")
    subprocess.run(["aarch64-linux-gnu-strip", "--strip-debug", str(d / "f62_rest.ko")], check=True)
    return (d / "f62_rest.ko").read_bytes()


def program(name, to):
    """a test program without libraries"""
    run(name, "aarch64-linux-gnu-gcc", "-static", "-s", "-O2", "-Wall", "-Wextra", "-Werror", "-o", to, HERE / f"{name}.c")
    return to.read_bytes()


# gpu-chip.c, a graphics chip that hangs: memory QEMU has and Linux is not told of
PLACES = {"/soc@0/gpu@18500000": (0x50400000, 0x5000), "/soc@0/system-controller@15860000": (0x50410000, 0x10000)}


def move(dtb):
    """the device tree's graphics chip, and what says whether it has power, are there"""
    for node, reg in PLACES.items():
        subprocess.run(["fdtput", "-t", "x", str(dtb), node, "reg", *(f"{v:x}" for v in reg)], check=True, stderr=subprocess.DEVNULL)
