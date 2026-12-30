#!/bin/bash
# The F62's own files of the ztOS built last, for a phone that already has ztOS:
# out/ztos-update.tgz, which ztos-update.sh there puts in place. Run it in WSL after
# build-system-f62.sh. (The whole system: pack-system.sh and write-system.ps1.)
set -euo pipefail
PORT=$(cd "$(dirname "$0")/.." && pwd)
R=${BASE:-$HOME/ztos-f62}/build/ztos/src/build/ztos/f62/root
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
layer=$PORT/ztos/samsung-f62
{
	find "$layer/overlay" -type f -printf '%P\n'
	# made during the build: the heat guard, the graphics chip's test, and what
	# the patches in ztos/ change of ztOS itself: its power manager and its settings
	printf '%s\n' usr/local/lib/zboot/{zguard,gpu-test} usr/local/sbin/zrnperfd usr/local/bin/ztsettings
	# what the chip for Wi-Fi and Bluetooth needs
	(cd "$R" && find usr/lib/firmware/brcm -name 'brcmfmac4375-*' -o -name 'bcm4375B1_*')
} | sort > "$W/files"
sed -n 's/^DEVICE_UNITS="\(.*\)"$/\1/p' "$layer/layer.sh" > "$W/units"
[ -s "$W/units" ]
while read -r f; do	# the overlay's have to be the ones in the system: else it was not built since the last change
	[ ! -e "$layer/overlay/$f" ] || cmp "$layer/overlay/$f" "$R/$f" || { echo "build-system-f62.sh layer first" >&2; exit 1; }
done < "$W/files"
tar -C "$R" --owner=0 --group=0 --numeric-owner -cf "$W/files.tar" -T "$W/files"
mkdir "$W/packages"	# those this phone needs beyond ztOS's own, as the build got them
for p in $(sed 's/#.*//' "$layer/packages.txt"); do
	d=$(cd "$R/var/lib/pacman/local" && ls -d "$p"-* | grep -xE "$p-[^-]+-[^-]+")
	cp "$R/../../../pkg-cache/$d"-*.pkg.tar.?? "$W/packages/"
done
tar -C "$W" --owner=0 --group=0 --numeric-owner -czf "$PORT/out/ztos-update.tgz" files units files.tar packages
echo "$(wc -l < "$W/files") files and $(ls "$W/packages" | wc -l) packages in out/ztos-update.tgz, $(du -k "$PORT/out/ztos-update.tgz" | cut -f1) KB"
echo PACK_UPDATE_OK
