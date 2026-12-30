# ztOS on the Samsung Galaxy F62 (SM-E625F, 8 GB)

A port of [ztOS](https://github.com/Zerone-Laboratories/ztOS) (commit 481382d, 0.2.3-BETA-1.3).
The loader, the kernel's drivers and the startup files come from the Galaxy S10 port,
[ztOS-beyond1lte](https://github.com/x13alx/ztOS-beyond1lte) (commit f7c94c8, GPL-3.0). The two
phones have nearly the same chip but are wired differently: **never put an S10 image on an F62**,
and never use the S10's way of switching the touchscreen on (it runs the F62's vibration motor).

## Where it stands (30 December 2026)

| | on the phone | in the emulator |
|---|---|---|
| Linux 7.3.7, screen, the three buttons, shell over USB | works | works |
| back to recovery by itself after a hang | works | cannot show it |
| storage: reading | works | works |
| touchscreen | works | works, with a pretend chip |
| storage: writing | works | works |
| all eight cores, 6.2 GB of memory filled and read back | works | works |
| ztOS: start, lock screen, start screen, Settings, Terminal, restart (40 s) | works | works |
| ztOS: switching off, with the cable in or out | works | works |
| ztOS: on again with the power button, with the cable, or without and plugged in later | works | works |
| ztOS: back to recovery by command | works | works |
| the processor's speed: up to 1.95, 2.4 and 2.08 GHz, by load and temperature | works | works, with a pretend power firmware |
| the battery: level, temperature, current | works | works, with a pretend battery |
| charging within Samsung's limits | works at a computer; a wall charger is not tried yet | works, with a pretend charger |
| the screen's own driver: whole pictures, 60 a second | works | works, with a pretend display |
| the graphics chip | works, ztOS moves at 60 frames a second | cannot show what it draws; ztOS uses it, and gets over one that hangs |
| Wi-Fi | works, tried at 5 GHz; online by itself 15 s into the start | works, with a simulated radio and router |
| Bluetooth | works: headphones paired and played (AAC) | works, with a pretend chip and speaker |
| brightness, the phone's own clock, vibration | not tried yet | works, with pretend chips |
| savings for the battery: a panel that really sleeps, slower memory, a storage link that sleeps, parts of the chip that rest | not tried yet | works, with pretend chips |
| calls, mobile data, the phone's own speaker, cameras | not ported | |

The emulator has none of the phone's own hardware. It cannot show how fast or how warm the phone
gets, nor whether its chips accept what they are told.

**What stands there as "not tried yet" has never run on a phone,** but a start image built from these sources
has it. So it is a new image, not the one the rest of this page tells about. Each of these parts has a switch
of its own in `/etc/ztos` (`f62-clock`, `f62-memory`, `f62-storage`, `f62-rest`), except the brightness, which
belongs to the screen's driver. The resting parts are switched off until each has been tried.

**Speed.** The bootloader leaves the processor at 1.05, 1.22 and 1.38 GHz (small, middle and big
cores), about half of what it can do. ztOS now takes it up to 1.95, 2.4 and 2.08 GHz when there is
work, and down to about 0.5 GHz when there is none. Measured on the phone:

| | the bootloader's speeds | now |
|---|---|---|
| frames a second while ztOS moves and the processor draws | 21 | 28 |
| a small, a middle, a big core by itself | 1 | 1.4, 1.9, 1.5 times as fast |
| all eight cores for three seconds | 9650 rounds of a calculation a second | 11700 |
| all eight cores for four minutes | 7600 | 8200 |
| warmest in these four minutes | 75 °C, programs had to leave the fast cores | 75 °C, they stayed |

What limits it is heat. With all eight cores at the top the chip gets 14 °C hotter within 40 ms, so
that lasts only for moments, and the heat guard looks a hundred times a second meanwhile. Each of
the 46 speeds was tried on the phone by itself: it had exactly the voltage that the phone's own power
firmware has in its table for it, and every calculation was right.

**Battery.** ztOS shows how full the battery is, and charges it, within the limits Samsung has set for this
phone, read from its own device tree:

- nothing goes in from 50 °C on or from 0 °C down, little below 5 °C, and no more than up to 4.15 V when
  the battery is warm (42 °C);
- at most 1.5 A and up to 4.27 V, and that counts as full. The phone's gauge says about 95 % there. Samsung
  allows 2.1 A at 5 V, and 4.38 V for a new battery, but it lasts longer this way;
- nothing goes in either if the temperature cannot be read, if there are more than 5 V on the cable, or if
  the charger does not take a setting. Should Linux hang, the charger stops by itself: on the phone it did
  after 77 s;
- when the battery is empty, or at 60 °C, the phone is switched off in good order.

It was tried at a computer, which gives half an ampere: 0.49 A came from the cable, and with the screen off
0.2 A of it went into the battery. With the screen on the phone uses all of that itself. A wall charger is
recognised as one that can give 3 A, but charging from one has not been tried yet. Fast charging at 9 V is
not used, and its chip never touched.

Unplugged, the battery went from 97 to 73 % in 3 hours 13 minutes, with the screen on for 42 of them: a full
one lasts about 13 hours that way. Nothing puts the phone to sleep yet, so it uses far too much with the
screen off as well.

Without the driver the bootloader's settings charge the battery for little more than the first minute of
each start: the charger's chip wants a sign of life every 80 s, and nobody gives it one.

**Graphics.** The graphics chip draws, a Mali-G76, with Linux's own driver and small changes to it. The driver
for the screen (`kernel/display/f62_display.c`) lets finished pictures take turns exactly when the panel asks
for one, 60 times a second. Measured on the phone:

| | the processor draws | the graphics chip draws |
|---|---|---|
| frames a second while ztOS moves | 28 | 60, none of 321 late |
| to draw one | 20 to 45 ms | 4 to 6 ms |

There is room to spare: at the 156 MHz the bootloader sets, where it stays, the chip can fill the whole
screen 600 times a second.

At each start `f62-graphics` first lets the chip draw six pictures that nobody sees and compares every
point. Only if they are right does the screen change hands. If the chip is wrong, hangs, or has no power,
its driver is taken away again, and the processor draws instead. **If the screen stays dark, restart with
the buttons within two minutes:** the next start goes without all this.

**Wi-Fi and Bluetooth** are the two halves of one chip, a BCM4375, wired in the F62 just as in the S10. The
driver for the PCI Express link that Wi-Fi is on comes from the S10 port, everything else is Linux's own.
On the phone ztOS joined a network from its settings, and has been online by itself after every start since.
Headphones paired and played there too, the first sound from this phone, and connect again by themselves when
they are switched on. Pair from the phone's own list: ztOS turns down a request that comes from the other side,
such as a PC, because it cannot ask you about it yet.

- At each start the chip gets its firmware and radio settings from ztOS. They belong to Broadcom and Samsung
  and are this phone's own, from `firmware/` in LineageOS's vendor partition (see Building).
- The chip sits on a module by Semco or by Murata, each with settings of its own, and says itself which. With a
  module that there are no settings for, Wi-Fi stays off.
- It sends by the rules of the country whose time zone the phone has.
- Right after a start the chip sometimes does not answer its driver (in two of the six starts so far). `f62-wifi`
  then switches it off and on and tries once more. That has worked each time and costs about a second and a half.
- Every such chip comes with the same address. Here each half gets one of its own, the same at every start.
- Both come up after the lock screen. If a start with them ends within two minutes, the next goes without.

## What is written to the phone

BOOT (the loader, the kernel and its startup files) and USERDATA (ztOS itself). Nothing else:
LineageOS's recovery stays, and the kernel refuses every write outside USERDATA, even to root.
LineageOS's own BOOT image and copies of the IMEI partitions are in `../phone-files`, which is
private: it also holds the phone's serial number and ids.

## Installing

Everything runs in PowerShell in the folder above this one, as
`powershell -ExecutionPolicy Bypass -File f62-port\scripts\<what is below>`.
**Step 5 erases everything LineageOS keeps on the phone.** Charge the phone first.

1. Phone into recovery: switched off with the cable in, hold Volume Up + Power. There: Advanced,
   Enable ADB (needed each time).
2. `flash-boot.ps1 check`, then `flash-boot.ps1 test -Image ztos`
3. Reboot system. There is no ztOS yet, so it stops in the rescue shell with LineageOS's data
   untouched. `rescue-shell.ps1 -Script f62-port\scripts\ztos-check.sh -Seconds 240` has to end
   with `ZTOS_CHECK_OK`: cores, memory, heat, writing. It overwrites one block of 4096 bytes in
   LineageOS's data and puts the old content back at once.
4. `rescue-shell.ps1 "touch /run/zboot.nopet"` brings it back to recovery in under a minute.
5. `write-system.ps1 check`, then `write-system.ps1 write -EraseUserdata` (a few minutes)
6. Reboot system.

If step 3 ends with anything else, do not go on: put LineageOS's boot image back.

**Back to LineageOS:** recovery, Enable ADB, `flash-boot.ps1 restore`. Up to step 4 that is all,
and everything is still there. After step 5 it also needs Factory reset in recovery, and starts
empty like a new phone.

## Using it

- User `ztos`, password `ztos`, asked for by `sudo` and, over the cable, by `ssh`. Change it with `passwd`
  in the terminal. Over Wi-Fi `ssh` takes no password, only a key: else anybody in the same network could
  get in with it (`/etc/ssh/sshd_config.d/10-f62.conf`). The lock screen opens with a swipe up.
- Over the cable: `ssh ztos@172.16.42.1`. The phone gives the PC its address. As root, with the
  key in `../phone-files/login-key`: `ztos-on-phone.ps1` (is everything all right?) or
  `ztos-on-phone.ps1 "<command>"`. Whoever has that key can do anything on the phone.
- Into recovery from ztOS: `sudo systemctl reboot --reboot-argument=recovery` in the terminal
  (45 s), or with the buttons as in step 1 above.
- Into the rescue shell instead of ztOS: hold Volume Down while the text scrolls at the start.
  It answers on telnet, 172.16.42.1, over the cable only, and as root without a password.
- Switched off it stays off, also with the cable in, and is not charged then. The power button, held for
  about three seconds, starts it. Not tried yet: plugging the cable in while it is off. The bootloader may
  start it then.
- It charges while ztOS runs. From a computer that is slow: switch the screen off meanwhile.
- The clock sets itself as soon as the phone is online. Until then it goes on from when the phone was last
  switched off or restarted, so it is slow by the time in between. To set it from the PC, in PowerShell:
  `ztos-on-phone.ps1 "date -s '$(Get-Date -Format s)'"`
- The battery: `f62-battery` in the terminal shows how full and how warm it is, and whether it is charged or
  why not. `/etc/ztos/f62-battery` says what the driver may do: `charge` it, or only look (`level`; then
  nothing charges it from about a minute after the start on). It explains the other settings, and counts
  from the next start on.
- Graphics: `f62-graphics` in the terminal shows who draws and whether the pictures come in time.
  `/etc/ztos/f62-graphics` says who may: `on` the chip, `screen` the processor but through the new driver,
  `off` the processor as the bootloader left things. It counts from the next start on. With the chip or
  `screen`, the text of a crash is not on the screen, only in the log mentioned below.
- Wi-Fi and Bluetooth: join a network and pair devices in Settings. `f62-wifi` and `f62-bluetooth` in the
  terminal show whether they are on, and if not, why. `/etc/ztos/f62-wifi` and `/etc/ztos/f62-bluetooth` say
  whether they may be, `on` or `off`. `dry` in the first one only lists in `dmesg` what its driver would do to
  switch the chip on. They count from the next start on. With the screen off and no cable in, ztOS switches
  Wi-Fi off after five minutes, or at once if "Suspend Wi-Fi on sleep" is on in Settings, and on again with
  the screen.
- Updates: with Wi-Fi ztOS looks for new versions of its programs once a day, and offers them under Updates.
  They come from Arch Linux, all at once, and nobody has tried that on this phone yet: leave them for now.
  What belongs to the F62, and the start image, does not come that way (see Building).
- The processor's speed: `f62-speed` in the terminal shows it. `/etc/ztos/f62-speed` has the most
  the small, middle and big cores may run at, in MHz: `1950 2400 2080` is all they can do,
  `1053 1222 1378` is what the bootloader sets. After a change:
  `sudo systemctl reload zboot-guards`. Without the file the bootloader's speeds stay from the next
  start on. A start with the drivers that ends within two minutes is followed by one without them.
  With the screen off ztOS itself keeps the processor slow, and programs on two of the small cores.
- Heat: from 74 °C on (68 °C if it has been warm for a while) the processor gets slower, down to the
  bootloader's speeds and below. 75 °C keeps all programs on the four small cores and 85 °C pauses
  them if the speed cannot be changed; if it can, that is 85 and 90 °C. 95 °C restarts the phone into
  recovery (`ztos/zguard.c`).
- If it hangs, it is back in recovery after about 30 s, and after ten minutes if it only stops at
  its startup text. The end of the kernel's log is then in `/sys/fs/pstore/pmsg-ramoops-0`.

## Building

In WSL (Ubuntu), in this folder. Sources and builds are in `~/ztos-f62`, results come to `out/`.
Each script says at its top what it does and needs.

    scripts/build-boot-f62.sh --ztos kernel
    scripts/build-boot-f62.sh --ztos loader
    scripts/build-boot-f62.sh --ztos image ../phone-files/boot-lineageos.img
    ZTOS_ZONE=<time zone> scripts/build-system-f62.sh base      # as root; an hour, 2 GB
    ZTOS_ZONE=<time zone> ZTOS_KEY=<file>.pub scripts/build-system-f62.sh layer     # as root; a minute,
                                                                # or four after a change to ztOS's programs
    scripts/pack-system.sh
    tests/run-all.sh                                            # everything but the phone; 8 minutes

The step `layer` takes the files of the chip for Wi-Fi and Bluetooth from `../phone-files/wifi-bluetooth-chip`,
or from the folder `ZTOS_CHIP` names: `bcmdhd_sta.bin_b1`, `bcmdhd_clm.blob`, `nvram.txt_CS01_semco_b1`,
`nvram.txt_1rh_es43_b1`, `bcm4375B1_semco_sem.hcd`, `bcm4375B1_semco.hcd` and `bcm4375B1_murata.hcd`, with their
`SHA256SUMS`. Without that folder it builds a ztOS that has neither.

**A phone that has ztOS already** need not be written anew. `scripts/pack-update.sh` packs the F62's own
files and packages out of the system built last (52 files, 4 packages, 4 MB). Copy `out/ztos-update.tgz` and
`scripts/ztos-update.sh` into `/run` on the phone, and there, as root: `sh /run/ztos-update.sh look` says
what would change, `write` changes it and keeps what was there before, `back` puts that back. Settings in
`/etc/ztos` stay, and all of it counts from the next start on. The start image in BOOT, which has the drivers,
is a separate step (`flash-boot.ps1`). Either can go first: a new one gets along with an old other one.

`out/f62-rescue.img`, `f62-storage.img` and `f62-touch.img` are the earlier test images, built again
whenever the startup files change. The ones that really ran on the phone are in `out/ran-on-phone`:
leave them as they are. `f62-ztos.img` there is what the phone has now, `f62-ztos-wrong-country.img` the one
before it, whose Wi-Fi chip refused the country it was told. The older ones are each without what came next:
`f62-ztos-without-radio.img` without Wi-Fi and Bluetooth, `f62-ztos-without-graphics.img` also without the
drivers for the battery, the graphics chip and the screen, `f62-ztos-without-speed.img` also without the one
for the processor's speed. The first version stops at its startup text when no computer is connected.

**Test every change to the startup files with a cold start as well.** A restart is not enough: the
power chip keeps through it what Android had set, and with the cable in there is always a computer at
the other end. Both hid a fault that showed only once the phone had really been switched off.
`test-system.py` does it by itself; by hand it is `start cold`.

The system contains fonts and pictures that belong to Microsoft and Nokia, as ztOS itself does, and the
chip's files. Keep it on this PC and this phone.

## What is where

- `kernel/` device trees, settings and patches: `ufs-read-only.patch` (no write reaches the
  storage), `ufs-write-window.patch` (except into the one range named once per start),
  `acpm-knows-txdone.patch` (Linux crashed when the driver for the power firmware was loaded a
  second time), `panfrost-g76-r1p0.patch` (a workaround for one more revision of the graphics chip: Samsung's
  driver for the F62 names it, but the phone tried here has r0p0, which had the workaround already),
  `panfrost-slots.patch` (Linux crashed when nothing answered in the chip's place), `pcie-exynos9820.patch`
  (the same for the link to the Wi-Fi chip, and time for that chip to wake up),
  `brcmfmac-4375-module.patch` (the chip's module and its own radio settings), `ufs-exynos9820.patch` (the
  storage link may sleep), `panfrost-tells-memory.patch` (the graphics chip says when it needs fast memory);
  `kernel/cpufreq/` the drivers for the processor's speed and for that of memory and buses; `kernel/battery/`
  the one for the battery: when to charge and how fast is in `f62-charge-rules.h`, the rest in `f62_battery.c`;
  `kernel/display/` the one for the screen and its brightness; `kernel/powerchip/` clock and vibration motor;
  `kernel/rest/` the parts of the chip that rest
- `uniloader/` the loader's F62 part; `initramfs/` the startup files; `ztos/` ztOS's device layer,
  `gpu-test.c` (is what the graphics chip draws right, and how fast is it?) and five patches to ztOS:
  `0001` adds the F62 to its installer, `0002` lets it use all cores on a phone without clock control (it
  kept every program on the slowest one), `0003` the same on a phone whose processor has to draw because
  there is no driver for the graphics chip, `0004` lets it take as much from a battery as fits its size
  (ztOS slows a phone down that uses more than 1 A, which is meant for a battery less than half as big),
  `0005` mends the Bluetooth page of the settings (every device was there three times, a tap during the
  search, half of the time, did nothing, and what was paired was forgotten when it disconnected)
- `scripts/` build, and `flash-boot.ps1`, `write-system.ps1`, `rescue-shell.ps1`,
  `storage-on-phone.ps1`, `touch-on-phone.ps1`, `ztos-check.sh`, `ztos-on-phone.ps1`, `ztos-update.sh`
  for the phone
- `tests/` one per part; `test-system.py` runs the whole of ztOS on an emulated F62 and can be
  tapped by hand (`start`, `tap`, `shot`). Its chip for Wi-Fi and Bluetooth, a router and a speaker are in
  `radio_chip.py`. For the phone itself: `on-phone-frames.sh` (how smoothly
  ztOS moves), `on-phone-heat.sh` (how warm it gets under load), `on-phone-speed.py` (every speed, one
  at a time, with its voltage and a sum to check; for a system without the speed control; rehearsed
  by `test-system.py trial`), `on-phone-battery.sh` (the battery's driver step by step, first only
  reading; for a system without it; rehearsed by `test-system.py trial-battery`), `on-phone-graphics.sh`
  (the same for the graphics chip and the screen: first only who it is, then pictures nobody sees, then the
  screen; rehearsed by `trial-graphics`, and `trial-both` has the drivers of the chip and the screen together)

Not in this repository: `out/` with everything that is built, and `../phone-files`, the private folder next to
this one (LineageOS's boot image, the login key, the chip's files, the copies of the IMEI partitions). The
commands on this page take this folder to be called `f62-port`.

## Licence

The scripts, the startup files, the tests and ztOS's device layer and patches: GPL-3.0 ([LICENSE](LICENSE)),
like ztOS and the S10 port they build on. What is in `kernel/` and `uniloader/`: GPL-2.0
([LICENSES/GPL-2.0.txt](LICENSES/GPL-2.0.txt)), like Linux and uniLoader. Where a file names another licence at
its top, that one counts.
