# The Galaxy F62 device layer, run by the installer inside the build namespace
# after the GSI part, with $R (the root), $DEVSRC (this folder), $P (pacman), step,
# cpin (copies without the owner) and ch (run in the root).
D=$DEVSRC

step "adding the Galaxy F62 device layer"
install -d "$R/vendor/ztos"
cpin "$D/vendor/ztos/." "$R/vendor/ztos/"
cpin "$D/overlay/." "$R/"

# made by f62-port/scripts/build-system-f62.sh: the guard, and what the kernel of
# the boot image has built in, so that modprobe knows
install -Dm755 "$D/made/zguard" "$R/usr/local/lib/zboot/zguard"
KVER=$(cat "$D/made/kernel-version")
install -d "$R/usr/lib/modules/$KVER"
install -m644 "$D"/made/modules.* "$R/usr/lib/modules/$KVER/"
ch depmod -a "$KVER"

# asks the graphics chip for pictures at each start, with the system's own Mesa
install -m644 "$D/made/gpu-test.c" "$R/usr/local/lib/zboot/"
ch cc -O2 -Wall -Wextra -Werror -o /usr/local/lib/zboot/gpu-test /usr/local/lib/zboot/gpu-test.c -lEGL -lGLESv2 -lgbm
rm "$R/usr/local/lib/zboot/gpu-test.c"

# the chip for Wi-Fi and Bluetooth: its firmware, and its settings for each maker's module
if [ -d "$D/made/brcm" ]; then
	install -m644 -t "$R/usr/lib/firmware/brcm" "$D"/made/brcm/*
else
	echo "without the chip's files (README): no Wi-Fi and no Bluetooth"
fi

# the base system's own kernel never starts here
if ch pacman -Qq linux-aarch64 > /dev/null 2>&1; then
	ch $P -Rdd linux-aarch64 > /dev/null
	rm -rf "$R"/boot/*
fi

# After a failed start, two scripts keep a counter on the Galaxy S9's CACHE
# partition, /dev/sda21 if nothing is labelled "cache". On the F62 that is another
# partition. Without the counter they carry on with the start instead of trying
# again, which is what they do on a phone that has no such partition.
for f in ztos-auto-recover ztos-fs-recovery-reset; do
	sed -i 's/^cache_mount() {$/&\n\treturn 1	# Galaxy F62: no other partition is ever touched/' "$R/usr/local/sbin/$f"
	grep -A1 '^cache_mount() {$' "$R/usr/local/sbin/$f" | grep -q 'return 1' || {
		echo "$f has changed: look at its cache_mount again" >&2
		exit 1
	}
done

# build-system-f62.sh with ZTOS_KEY: the holder of that key logs in as root, which so far
# is possible over the USB cable only
rm -rf "$R/root/.ssh"
if [ -e "$D/made/login-key.pub" ]; then
	install -d -m700 "$R/root/.ssh"
	install -m600 "$D/made/login-key.pub" "$R/root/.ssh/authorized_keys"
fi

DEVICE_UNITS="zboot-guards f62-speed f62-memory f62-storage f62-rest f62-battery f62-clock f62-graphics f62-wifi f62-bluetooth bluetooth f62-good.timer zboot-usb-gadget zboot-usb-dhcp zboot-firstboot serial-getty@ttyGS0"
# Android apps in a container: its image comes over the network at the first start, and
# nobody has tried that on this phone
DEVICE_OFF="waydroid-container ztos-waydroid-images"
