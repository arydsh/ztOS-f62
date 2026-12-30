"""What stands in for the F62's radio chip in the emulated phone of test-system.py.

Wi-Fi is two of Linux's own simulated radios (mac80211_hwsim). The first one is where the
phone has its chip, on a PCI port, with the address the maker gave every such chip. It
appears when the driver for that port is loaded, the place of which it takes. The second
one is for a router.

Bluetooth is this file as a program, at the other end of a serial port:

  radio_chip.py <socket> <file for what it was given>

Like the real chip it comes up with an address many have, takes its firmware in pieces and
has another name after that. A speaker and a watch are near it. The speaker can be paired
with, and takes music. Nobody can connect to the watch.
"""
import hashlib
import os
import re
import select
import shutil
import socket
import struct
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
PORT = 0x9040000	# QEMU's second serial port


def wifi(kout, d):
    """the simulated radios as pcie-exynos9820.ko, for the kernel built in kout"""
    shutil.rmtree(d, ignore_errors=True)
    d.mkdir(parents=True)
    for f in (kout / "source/drivers/net/wireless/virtual").glob("mac80211_hwsim*"):
        shutil.copy(f, d)
    shutil.copy(HERE / "radio-chip.c", d)
    f = d / "mac80211_hwsim_main.c"
    text = f.read_text()
    for old, new in (
            ('#include "mac80211_hwsim_i.h"\n',
             '#include "mac80211_hwsim_i.h"\nint radio_chip_on(void);\nstruct device *radio_chip(void);\nextern const u8 radio_chip_address[ETH_ALEN];\n'),
            ("\tif (channels < 1)\n\t\treturn -EINVAL;\n", "\tif (channels < 1)\n\t\treturn -EINVAL;\n\n\terr = radio_chip_on();\n\tif (err)\n\t\treturn err;\n"),
            ("param = { 0 };\n\n\t\tparam.channels = channels;\n", "param = { 0 };\n\n\t\tparam.channels = channels;\n\t\tparam.perm_addr = i ? NULL : radio_chip_address;\n"),
            ("\tSET_IEEE80211_DEV(hw, data->dev);\n", "\tSET_IEEE80211_DEV(hw, idx ? data->dev : radio_chip());\n")):
        if text.count(old) != 1:
            raise SystemExit(f"radio_chip: the simulated radio is not as expected at {old!r}")
        text = text.replace(old, new)
    f.write_text(text)
    (d / "Makefile").write_text("obj-m := pcie-exynos9820.o\npcie-exynos9820-y := mac80211_hwsim_main.o mac80211_hwsim_nan.o radio-chip.o\n")
    r = subprocess.run(["make", "-C", str(kout / "source"), f"O={kout}", "-j8", "ARCH=arm64", "CROSS_COMPILE=aarch64-linux-gnu-", f"M={d}",
                        "modules"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, env=dict(os.environ, LC_ALL="C"))
    if r.returncode or "warning:" in r.stdout:
        raise SystemExit(f"radio_chip: {r.stdout[-3000:]}")
    return d / "pcie-exynos9820.ko"


def describe(dts, parent):
    """the device tree with that serial port, and with the phone's own words about what is on it"""
    chip = re.search(r"^\t+bluetooth \{\n.*?^\t+\};\n", dts, re.S | re.M)[0]
    # QEMU's interrupt for this port is that of one of the F62's pins, which nothing moves here
    dts, n = re.subn(r"(\binterrupts = <(?:0x00 0x[0-9a-f]+ 0x04 )+)0x00 0x08 0x04 ", r"\g<1>0x00 0xf8 0x04 ", dts)
    if n != 1:
        raise SystemExit(f"radio_chip: {n} places have interrupt 8")
    return dts + f"""
/ {{
	radio_clock: clock-radio {{
		compatible = "fixed-clock";
		#clock-cells = <0>;
		clock-frequency = <48000000>;
	}};
	pl011@{PORT:x} {{
		compatible = "arm,pl011", "arm,primecell";
		reg = <0 {PORT:#x} 0x1000>;
		interrupt-parent = <0x{parent}>;
		interrupts = <0 8 4>;
		clocks = <&radio_clock>, <&radio_clock>;
		clock-names = "uartclk", "apb_pclk";
{chip}	}};
}};
"""


# --- Bluetooth ---------------------------------------------------------------------
MAKERS = "43:45:c0:00:1f:ac"
SPEAKER, WATCH = ("00:1a:7d:11:22:33", "Test speaker"), ("00:1a:7d:44:55:66", "Test watch")
# what it can do: like a usual chip for both kinds of Bluetooth, without the newer extras
FEATURES = bytes.fromhex("bffecffedbff7b87"), bytes(8), bytes(8)


def wire(address):
    return bytes.fromhex(address.replace(":", ""))[::-1]


def seq(*parts):	# in the words Bluetooth devices describe their services with
    d = b"".join(parts)
    return bytes((0x35, len(d))) + d


def number(n):
    return struct.pack(">BH", 0x09, n)


def uuid(n):
    return struct.pack(">BH", 0x19, n)


def words(*parts):
    """what a device says about itself: (kind, content)"""
    return b"".join(bytes((len(d) + 1, kind)) + d for kind, d in parts)


class Speaker:
    """the other end of a connection: L2CAP's channels, and on them its services (SDP) and music (AVDTP)"""
    LINK = struct.pack("<H", 11)
    FEATURES = bytes.fromhex("bffecffe9bff7987"), b"\1" + bytes(7)	# no low energy. It pairs without a PIN
    # it takes music, by AVDTP 1.3 on port 25
    SERVICE = seq(number(0), b"\x0a\0\1\0\1", number(1), seq(uuid(0x110B)), number(4), seq(seq(uuid(0x100), number(25)), seq(uuid(25), number(0x103))),
                  number(5), seq(uuid(0x1002)), number(9), seq(seq(uuid(0x110D), number(0x103))))
    TAKES = b"\1\0\7\6\0\0\xff\xff\2\x35"	# SBC, which every device knows, in all its forms

    def __init__(self, put, note):
        self.put, self.note = put, note
        self.channels, self.part, self.heard, self.loud = {}, b"", 0.0, 0.0

    def send(self, channel, d):
        self.put(b"\2" + self.LINK[:1] + b"\x20" + struct.pack("<HHH", len(d) + 4, len(d), channel) + d)

    def take(self, first, d):
        self.part = d if first else self.part + d
        if len(self.part) < 4 or len(self.part) < 4 + int.from_bytes(self.part[:2], "little"):
            return	# there is more to come
        channel, d = int.from_bytes(self.part[2:4], "little"), self.part[4:]
        if channel == 1:
            self.signal(d)
        elif channel in self.channels:
            does, theirs = self.channels[channel]
            does(theirs, d)

    def signal(self, d):
        code, number, n = struct.unpack_from("<BBH", d)
        d = d[4:4 + n]
        answer = lambda code, d, number=number: self.send(1, struct.pack("<BBH", code, number, len(d)) + d)
        if code == 2:	# a new channel. The second one for music is for the music itself
            port, theirs = struct.unpack("<HH", d)
            ours = 0x40 + len(self.channels)
            controlled = any(does == self.control for does, _ in self.channels.values())
            self.channels[ours] = self.services if port == 1 else self.hear if controlled else self.control, theirs
            answer(3, struct.pack("<HHHH", ours, theirs, 0, 0))
            answer(4, struct.pack("<HHBBH", theirs, 0, 1, 2, 1021), 1 + ours % 128)	# up to 1021 bytes at once
        elif code == 4:
            answer(5, struct.pack("<HHH", self.channels[int.from_bytes(d[:2], "little")][1], 0, 0))
        elif code == 6:
            self.channels[int.from_bytes(d[:2], "little")] = lambda *_: None, 0
            answer(7, d)
        elif code == 10:	# it has nothing beyond the basics
            answer(11, d + bytes(6) if d == b"\2\0" else d + b"\1\0")

    def services(self, to, d):
        kind, at = d[5 + 2], 5 + 3	# the first thing looked for, short or long
        what = int.from_bytes(d[at:at + (2 if kind == 0x19 else 4)], "big")
        found = seq(self.SERVICE) if what in (0x100, 0x1002, 0x110B, 25) else seq()
        self.send(to, struct.pack(">B2sHH", 7, d[1:3], len(found) + 3, len(found)) + found + b"\0")

    def control(self, to, d):
        if d[0] & 3 == 0:
            self.send(to, bytes((d[0] | 2, d[1])) + {1: b"\4\x08", 2: self.TAKES, 12: self.TAKES}.get(d[1], b""))
            if d[1] in (8, 9, 10):	# closed, paused, given up
                self.stops()

    def hear(self, _, d):	# after 12 bytes of RTP: how many pieces, and the pieces. Each says how loud its bands are
        head = d[14]
        if d[13] != 0x9C:
            return self.note("noise", d[:20].hex())
        bands, joint = 8 if head & 1 else 4, head >> 2 & 3 == 3
        seconds = (d[12] & 15) * 4 * ((head >> 4 & 3) + 1) * bands / (16000, 32000, 44100, 48000)[head >> 6]
        self.heard += seconds
        if max(b >> 4 for b in d[17 + joint:][:bands // 2]) > 4:
            self.loud += seconds

    def stops(self):
        if self.heard:
            self.note(f"heard {self.heard:.1f} s, loud for {self.loud:.1f} s")
        self.heard, self.loud = 0.0, 0.0


class Chip:
    def __init__(self, line, given):
        self.line, self.given = line, given
        self.address, self.loading, self.ready = wire(MAKERS), None, False
        self.later, self.speaker = [], None

    def note(self, *what):
        print(*what, file=self.given, flush=True)

    def put(self, data, after=0.0):
        self.later.append((time.monotonic() + after, data))
        self.later.sort(key=lambda e: e[0])

    def event(self, code, data, after=0.0):
        self.put(bytes((4, code, len(data))) + data, after)

    def done(self, command, data=b""):
        self.event(0x0E, struct.pack("<BHB", 1, command, 0) + data)

    def started(self, command):
        self.event(0x0F, struct.pack("<BBH", 0, 1, command))

    def link(self, command, data):
        """what happens between the chip and the speaker: connecting, pairing, encrypting. Was the command about that?"""
        who, link = wire(SPEAKER[0]), Speaker.LINK
        if command == 0x0405:
            there = data[:6] == who
            self.note("connects" if there else "finds nobody", ":".join(f"{b:02x}" for b in data[5::-1]))
            self.speaker = Speaker(self.put, self.note) if there else None
            steps = [(0x03, (b"\0" + link if there else b"\4\0\0") + data[:6] + b"\1\0")]
        elif command == 0x0406:
            if self.speaker:
                self.speaker.stops()
            self.note("disconnects")
            steps = [(0x05, b"\0" + link + b"\x16")]
        else:
            steps = {
                0x0411: [(0x17, who)],	# pair: do you have a key?
                0x040B: [(0x06, b"\0" + link)],	# yes, that will do
                0x040C: [(0x31, who)],	# no: what can you show, and what can be typed there?
                0x042B: [(0x32, who + b"\3\0\4"), (0x33, who + bytes(4))],	# the speaker nothing at all. Go on?
                0x042C: [(0x36, b"\0" + who), (0x18, who + bytes(range(16)) + b"\4"), (0x06, b"\0" + link)],	# yes: here is the key
                0x0413: [(0x08, b"\0" + link + b"\1")],
                0x041B: [(0x0B, b"\0" + link + Speaker.FEATURES[0])],
                0x041C: [(0x23, b"\0" + link + b"\1\1" + Speaker.FEATURES[1])]}.get(command)
        if command in (0x040B, 0x042C):
            self.note("the old key" if command == 0x040B else "a new key")
        if steps and command in (0x040B, 0x040C, 0x042B, 0x042C):
            self.done(command, who)
        elif steps:
            self.started(command)
        for code, d in steps or ():
            self.event(code, d, 0.05)
        return bool(steps)

    def command(self, command, data):
        if self.loading is not None and command != 0xFC2E:	# a piece of its firmware
            self.loading.update(struct.pack("<HB", command, len(data)) + data)
            if command == 0xFC4E:
                self.note("firmware", self.loading.hexdigest())
                self.loading, self.ready = None, True
            return self.done(command)
        name = b"BCM4375B1 pretended" if self.ready else b"BCM4362A2"
        answers = {
            0x1001: struct.pack("<BHBHH", 9, 0x1111 if self.ready else 0, 9, 15, 0x1111),	# Bluetooth 5.0, by Broadcom
            0x1002: bytes(64), 0x1003: FEATURES[0], 0x1005: struct.pack("<HBHH", 1021, 64, 8, 1), 0x1009: self.address,
            0x0C12: bytes(4), 0x0C14: name.ljust(248, b"\0"), 0x0C1B: struct.pack("<HH", 0x800, 0x12), 0x0C23: bytes(3), 0x0C25: b"\x60\0",
            0x0C38: b"\2", 0x0C39: b"\1\x33\x8b\x9e", 0x0C46: b"\0", 0x0C58: b"\0", 0x2002: struct.pack("<HB", 251, 8), 0x2003: b"\1" + bytes(7),
            0x2007: b"\0", 0x200F: b"\x10", 0x201C: b"\xff" * 5 + bytes(3), 0x2023: struct.pack("<HH", 27, 328), 0x202A: b"\x10",
            0x1405: Speaker.LINK + b"\xce", 0xFC6E: bytes(8), 0xFC79: bytes((161, 0, 0, 0, 0, 0))}
        if self.link(command, data):
            return None
        if command == 0x1004:
            return self.done(command, bytes((data[0], 2)) + FEATURES[min(data[0], 2)])
        if command == 0xFC2E:
            self.loading = hashlib.sha256()
        elif command == 0xFC01:
            self.address = data
            self.note("address", ":".join(f"{b:02x}" for b in data[::-1]))
        elif command == 0xFC18:
            self.note("speed", struct.unpack_from("<I", data, 2)[0])
        elif command == 0x0401:	# look for others: they answer at once
            self.started(command)
            self.note("looks")
            who = wire(SPEAKER[0]), words((9, SPEAKER[1].encode()), (3, b"\x0b\x11"))
            self.event(0x2F, struct.pack("<B6sBB3sHb", 1, who[0], 1, 0, b"\x14\x04\x24", 0, -50) + who[1].ljust(240, b"\0"), 0.3)
            return self.event(0x01, b"\0", 1)
        elif command == 0x200C and data[0]:
            self.note("listens")
            for kind, said in ((0, words((1, b"\6"), (0x19, b"\xc0\0"))), (4, words((9, WATCH[1].encode())))):
                self.event(0x3E, struct.pack("<BBBB6sB", 2, 1, kind, 0, wire(WATCH[0]), len(said)) + said + struct.pack("b", -60), 0.3)
        elif command == 0x0419:	# what is your name?
            self.started(command)
            return self.event(0x07, b"\0" + data[:6] + SPEAKER[1].encode().ljust(248, b"\0"), 0.1)
        elif command == 0x200D:	# connect to the watch
            self.note("asked", f"{command:#06x}")
            return self.event(0x0F, struct.pack("<BBH", 0x0C, 1, command))
        self.done(command, answers.get(command, b""))

    def run(self):
        got = b""
        while True:
            wait = max(0.0, self.later[0][0] - time.monotonic()) if self.later else None
            if select.select([self.line], [], [], wait)[0]:
                d = self.line.recv(65536)
                if not d:
                    return
                got += d
            while self.later and self.later[0][0] <= time.monotonic():
                self.line.sendall(self.later.pop(0)[1])
            while len(got) >= 4:
                n = {1: 4 + got[3], 2: 5 + int.from_bytes(got[3:5], "little"), 3: 4 + got[3]}.get(got[0], 0)
                if not n:
                    self.note("noise", got[:8].hex())
                    got = got[1:]
                elif len(got) < n:
                    break
                else:
                    if got[0] == 1:
                        self.command(int.from_bytes(got[1:3], "little"), got[4:n])
                    elif got[0] == 2 and self.speaker:
                        self.event(0x13, b"\1" + Speaker.LINK + b"\1\0")	# sent: there is room for another one
                        self.speaker.take(got[2] >> 4 & 3 != 1, got[5:n])
                    got = got[n:]


if __name__ == "__main__":
    line = socket.socket(socket.AF_UNIX)
    for i in range(100):
        try:
            line.connect(sys.argv[1])
            break
        except OSError:
            time.sleep(0.1)
    with open(sys.argv[2], "w") as given:
        try:
            Chip(line, given).run()
        except (BrokenPipeError, ConnectionResetError):	# the phone is gone
            pass
