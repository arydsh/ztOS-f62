# ztOS on the Samsung Galaxy F62

A port of [ztOS](https://github.com/Zerone-Laboratories/ztOS) (0.2.3-BETA-1.3) to the Galaxy F62 (SM-E625F, 8 GB).
The loader, drivers and startup files build on the Galaxy S10 port,
[ztOS-beyond1lte](https://github.com/x13alx/ztOS-beyond1lte).

> **Experimental.** Installing erases the phone and needs an unlocked bootloader. Never put a Galaxy S10
> image on an F62: the chip is nearly the same, the wiring is not.

| Starting (emulator) | Home screen | Settings | Terminal |
|---|---|---|---|
| <img src="docs/images/start-up.png" width="200" alt="ztOS starting"> | <img src="docs/images/home.png" width="200" alt="Home screen with tiles"> | <img src="docs/images/settings.png" width="200" alt="Settings"> | <img src="docs/images/terminal.png" width="200" alt="Terminal with keyboard"> |

The last three are screenshots from the phone, taken before Wi-Fi and Bluetooth worked.

## Status

| | |
|---|---|
| Screen, touch, buttons, storage | works |
| ztOS: start, restart, switching off | works |
| Processor speed control and heat protection | works |
| Graphics chip, 60 frames a second | works |
| Wi-Fi | works |
| Bluetooth | works, tried with headphones |
| Battery level and charging | works from a computer; wall charger not tried |
| Brightness, clock, vibration | in the sources, **never run on a phone** |
| Longer battery life (display, memory, storage and unused parts rest) | in the sources, **never run on a phone** |
| Phone's own speaker, calls, mobile data, cameras | not ported |

A full battery lasts about 13 hours for now, because nothing puts the phone to sleep yet.

## Installing

You need LineageOS's recovery on the phone, and on the PC this folder, named `f62-port`, with a folder
`phone-files` next to it that holds LineageOS's boot image as `boot-lineageos.img`. Build the images first
(see [Building](#building)) and charge the phone.

Run the scripts in PowerShell from the folder above this one:
`powershell -ExecutionPolicy Bypass -File f62-port\scripts\<script>`

1. Start recovery: phone off, cable in, hold Volume Up + Power. Then Advanced, Enable ADB.
2. `flash-boot.ps1 check`, then `flash-boot.ps1 test -Image ztos`
3. Reboot system. It stops in a rescue shell. Run
   `rescue-shell.ps1 -Script f62-port\scripts\ztos-check.sh -Seconds 240`.
   Go on only if it ends with `ZTOS_CHECK_OK`.
4. `rescue-shell.ps1 "touch /run/zboot.nopet"` goes back to recovery. Enable ADB again.
5. `write-system.ps1 check`, then `write-system.ps1 write -EraseUserdata`. **This erases the phone's data.**
6. Reboot system.

Only BOOT and USERDATA are written.

**Back to LineageOS:** in recovery, `flash-boot.ps1 restore`. After step 5, also do a Factory reset there.

## Using it

- User `ztos`, password `ztos`; change it with `passwd`.
- Over the cable: `ssh ztos@172.16.42.1`. Over Wi-Fi, `ssh` accepts keys only.
- Pair Bluetooth devices from the phone's own list.
- Leave ztOS's system updates alone for now: they have not been tried on this phone.
- Status in the terminal: `f62-battery`, `f62-graphics`, `f62-speed`, `f62-wifi`, `f62-bluetooth`. Each has a
  settings file of the same name in `/etc/ztos`, which counts from the next start on.
- Into recovery: `sudo systemctl reboot --reboot-argument=recovery`
- **Screen stays dark?** Restart with the buttons within two minutes: the next start goes without the
  graphics driver. After a hang the phone returns to recovery by itself.

## Building

In WSL (Ubuntu), in this folder. Sources go to `~/ztos-f62`, results to `out/`. Each script explains itself at
its top.

    scripts/build-boot-f62.sh --ztos kernel
    scripts/build-boot-f62.sh --ztos loader
    scripts/build-boot-f62.sh --ztos image ../phone-files/boot-lineageos.img
    ZTOS_ZONE=<time zone> scripts/build-system-f62.sh base                          # as root
    ZTOS_ZONE=<time zone> ZTOS_KEY=<file>.pub scripts/build-system-f62.sh layer     # as root
    scripts/pack-system.sh
    tests/run-all.sh

Wi-Fi and Bluetooth need the phone's own firmware files in `../phone-files/wifi-bluetooth-chip`;
`scripts/build-system-f62.sh` checks for them. Without that folder ztOS is built without both.

To update a phone that already runs ztOS, use `scripts/pack-update.sh` and `scripts/ztos-update.sh`.

Do not share the built images: they contain fonts and pictures of Microsoft and Nokia, and firmware of
Samsung and Broadcom.

## What is where

| | |
|---|---|
| `kernel/` | device trees, drivers and patches for Linux |
| `uniloader/` | the loader's F62 part |
| `initramfs/` | startup files |
| `ztos/` | ztOS's device layer and patches |
| `scripts/` | building, installing, updating |
| `tests/` | tests, including the whole system on an emulated F62 |
| `docs/images/` | the pictures on this page |

## Licence

GPL-3.0 ([LICENSE](LICENSE)); `kernel/` and `uniloader/` are GPL-2.0
([LICENSES/GPL-2.0.txt](LICENSES/GPL-2.0.txt)). Where a file names another licence at its top, that one counts.
