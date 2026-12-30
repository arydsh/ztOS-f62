#!/bin/bash
# Build ztOS's system for the Galaxy F62: one ext4 file system for USERDATA.
#
#   build-system-f62.sh base     Arch Linux ARM, its packages, ztOS's programs: about
#                                an hour, 2 GB to download
#   build-system-f62.sh layer    then ztOS's and the F62's files, and the image: minutes
#
# Run it in WSL as root (wsl -d Ubuntu -u root). root only makes the contained space
# the work happens in. In there the build is root over its own files and nobody to
# the rest of the computer, and the Windows drives are out of its sight.
#
# It is ztOS's own build (installer/ztos_installer/build.py) with the patch and the
# device layer in ../ztos. Every download is Arch Linux ARM's, checked against its
# signatures, except zrn-sdk, which ztOS takes from its own GitHub at a fixed commit.
# The files of the chip for Wi-Fi and Bluetooth are the phone's own (README), in
# ../phone-files/wifi-bluetooth-chip or the folder ZTOS_CHIP names.
#
# Settings: ZTOS_USER, ZTOS_PASSWORD, ZTOS_HOST, ZTOS_ZONE, and ZTOS_KEY, the file of an
# SSH public key whose holder may log in as root (nobody without it). The result is
# ~/ztos-f62/build/ztos/src/build/ztos/f62/root.img.
set -euo pipefail
export LC_ALL=C.UTF-8 PATH=/usr/sbin:/usr/bin:/sbin:/bin
cd /

OWNER=${OWNER:-$(id -nu 1000)}
BASE=${BASE:-$(getent passwd "$OWNER" | cut -d: -f6)/ztos-f62}
W=$BASE/build/ztos
SRC=$W/src
DIR=$SRC/build/ztos/f62
ALARM=$BASE/dl/alarm/ArchLinuxARM-aarch64-latest.tar.gz
ALARM_SHA=42a4eeaa038994ffd31fa173256ef2f0ef511358eeb41b9ea1f8626391b9b319	# signature checked on 2026-12-29
ZTOS_COMMIT=481382da095d97126f4aaee3ac78c1134c40b841				# 0.2.3-BETA-1.3
MIRRORS="dk.mirror.archlinuxarm.org fr.mirror.archlinuxarm.org ca.us.mirror.archlinuxarm.org mirror.archlinuxarm.org"

die() { echo "build-system-f62: $*" >&2; exit 1; }

# --- 1. as the owner: ztOS with the F62 in it ------------------------------------------
sources() {	# sources <f62-port> base|layer
	local port=$1 layer=$SRC/devices/samsung-f62 k=$BASE/build/ztos-boot/linux-7.3.7/out-f62
	local from="$ZTOS_COMMIT $(cat "$port"/ztos/0*.patch | sha256sum | cut -c1-16)"
	mkdir -p "$SRC"
	if [ "$(cat "$SRC/.made-from" 2>/dev/null)" != "$from" ]; then
		echo "== ztOS ${ZTOS_COMMIT:0:7} and the patch"
		git -C "$BASE/src/ztOS" cat-file -e $ZTOS_COMMIT || die "no ztOS $ZTOS_COMMIT in $BASE/src/ztOS"
		find "$SRC" -mindepth 1 -maxdepth 1 ! -name build -exec rm -rf {} +	# build/ is the last build
		git -C "$BASE/src/ztOS" archive $ZTOS_COMMIT | tar -C "$SRC" -xf -
		local p
		for p in "$port"/ztos/0*.patch; do patch -d "$SRC" -p1 -s -F0 < "$p" || die "$p does not apply"; done
		echo "$from" > "$SRC/.made-from"
	fi

	echo "== the F62's layer"
	! grep -rlI $'\r' "$port/ztos" || die "these files have Windows line ends"
	rm -rf "${layer:?}"
	mkdir -p "$layer"
	cp -r --no-preserve=mode,ownership "$port/ztos/samsung-f62/." "$layer/"
	find "$layer" -type d -exec chmod 755 {} +
	find "$layer" -type f -exec chmod 644 {} +
	chmod 755 "$layer"/overlay/usr/local/sbin/* "$layer"/overlay/usr/lib/systemd/system-shutdown/*
	mkdir "$layer/made"
	aarch64-linux-gnu-gcc -static -s -O2 -Wall -Wextra -Werror -o "$layer/made/zguard" "$port/ztos/zguard.c"
	cp "$port/ztos/gpu-test.c" "$layer/made/"	# needs the new system's libraries, so it is made there
	if [ "$2" = layer ]; then
		[ -f "$k/include/config/kernel.release" ] || die "build the kernel first: build-boot-f62.sh --ztos kernel"
		cp "$k/include/config/kernel.release" "$layer/made/kernel-version"
		cp "$k/modules.builtin" "$k/modules.builtin.modinfo" "$layer/made/"
		[ -z "${ZTOS_KEY:-}" ] || ssh-keygen -l -f "$ZTOS_KEY" || die "$ZTOS_KEY is no public key"
		[ -z "${ZTOS_KEY:-}" ] || cp "$ZTOS_KEY" "$layer/made/login-key.pub"
		: > "$layer/made/modules.order"	# the kernel's few loadable drivers are in the startup files
		local chip=${ZTOS_CHIP:-$port/../phone-files/wifi-bluetooth-chip} b=$layer/made/brcm
		if [ -d "$chip" ]; then	# under the names Linux asks for: brcmfmac-4375-module.patch and f62-bluetooth
			(cd "$chip" && sha256sum -c --quiet SHA256SUMS) || die "a file in $chip is damaged"
			mkdir "$b"
			cp "$chip/bcmdhd_sta.bin_b1" "$b/brcmfmac4375-pcie.bin"
			cp "$chip/bcmdhd_clm.blob" "$b/brcmfmac4375-pcie.clm_blob"
			tr -d '\r' < "$chip/nvram.txt_CS01_semco_b1" | tee "$b/brcmfmac4375-pcie.samsung,f62-33-51.txt" > "$b/brcmfmac4375-pcie.samsung,f62-33-53.txt"
			tr -d '\r' < "$chip/nvram.txt_1rh_es43_b1" > "$b/brcmfmac4375-pcie.samsung,f62-22-43.txt"
			cp "$chip"/bcm4375B1_*.hcd "$b/"
		fi
	fi

	mkdir -p "$DIR"
	ln -sf "$ALARM" "$SRC/build/alarm.tar.gz"
}

# --- 2. as root in the contained space -------------------------------------------------
inside() {	# inside base|layer
	local r=$DIR/root m
	[ "$(cat /proc/self/uid_map | wc -l)" = 2 ] && ! ls /mnt/c/* > /dev/null 2>&1 || die "not in the contained space"
	if [ ! -e "$r/.ztos-unpacked" ]; then
		[ "$1" = base ] || die "run \"base\" first"
		echo "== unpacking Arch Linux ARM"
		echo "$ALARM_SHA  $ALARM" | sha256sum -c --quiet - || die "wrong checksum for $ALARM"
		rm -rf "$r"
		mkdir -p "$r"
		bsdtar -xpf "$ALARM" -C "$r" --no-xattrs --no-acls --no-fflags
		grep -qE '^SigLevel *= *Required( |$)' "$r/etc/pacman.conf" || die "its pacman does not insist on signatures"
		for m in $MIRRORS; do echo "Server = http://$m/\$arch/\$repo"; done > "$r/etc/pacman.d/mirrorlist"
		touch "$r/.ztos-unpacked"	# build.py goes on from here
	fi
	exec python3 -I - "$SRC" "$1" <<-'PY'
		import os, sys
		src, mode = sys.argv[1:]
		sys.path.insert(0, src + "/installer")
		from ztos_installer import build as b
		show = print
		# its steps, without the progress bar it draws over itself
		b.print = lambda *a, **k: a and k.get("end") != "" and show(*a, **k)
		s = b.Settings(target="f62", user=os.environ["ZTOS_USER"], password=os.environ["ZTOS_PASSWORD"],
		               hostname=os.environ["ZTOS_HOST"], timezone=os.environ["ZTOS_ZONE"])
		# its one long script in two halves, each with the same beginning
		first, then = 'step "setting up package signing keys"', 'step "adding ztOS\'s files"'
		programs = 'step "building ztMETRO and its apps"'
		assert b.STAGE.count(first) == b.STAGE.count(programs) == b.STAGE.count(then) == 1
		# what ztOS's programs in the root were made from
		made_from = open(src + "/.made-from").read().strip()
		b.STAGE = b.STAGE.replace(then, f'echo "{made_from}" > "$R/.f62-base"\n{then}')
		if mode == "base":
		    b.STAGE = b.STAGE[:b.STAGE.index(then)] + "echo STAGE-OK\n"
		    b.build_apps = lambda *a: None	# needs what this half installs
		else:
		    root = s.dir / "root"
		    if not (root / ".f62-base").exists():
		        sys.exit("build-system-f62: run \"base\" first")
		    # an account made by an earlier run would keep what its home got then
		    # and ztOS's programs are only compiled again if its source or a patch has changed
		    start = then if (root / ".f62-base").read_text().strip() == made_from else programs
		    # what packages.txt has got since, in the versions that fit the rest
		    add = '''new=$(ch pacman -T $(sed 's/#.*//' "$DEVSRC/packages.txt") || :)
		if [ -n "$new" ]; then step "installing" $new; ch $P -S --overwrite etc/bluetooth/main.conf $new; fi
		'''
		    b.STAGE = b.STAGE[:b.STAGE.index(first)] + 'ch userdel -r "$USERNAME" > /dev/null 2>&1 || :\n' + add + b.STAGE[b.STAGE.index(start):]
		    # Qt's uic, which the apps' forms are made with, is the new system's own: this
		    # computer needs no Qt
		    uic = s.dir / "tools/pyside6-uic"
		    uic.parent.mkdir(exist_ok=True)
		    uic.write_text(f"#!/bin/sh\nexec qemu-aarch64 -L '{root}' '{root}/usr/lib/qt6/uic' -g python \"$@\"\n")
		    uic.chmod(0o755)
		    os.environ["PATH"] = f"{uic.parent}:{os.environ['PATH']}"
		try:
		    b.run_stage(s, s.dir / f"{mode}.log")
		except b.Fail as e:
		    sys.exit(f"build-system-f62: {e}")
	PY
}

# --- 0. from outside ---------------------------------------------------------------------
case ${1:-} in
base | layer) ;;
_sources) sources "$2" "$3"; exit ;;
_inside) inside "$2"; exit ;;
*) sed -n '2,19s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
[ "$(id -u)" = 0 ] || die "run it as root: wsl -d Ubuntu -u root"
[ -f /proc/sys/fs/binfmt_misc/qemu-aarch64 ] || die "ARM programs do not run here (package qemu-user-binfmt)"
PORT=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$W"; chown "$OWNER:" "$BASE/build" "$W"
install -m755 "$0" "$W/build-system-f62.sh"	# the space inside does not see the Windows drives
runuser -u "$OWNER" -- env OWNER="$OWNER" BASE="$BASE" bash "$W/build-system-f62.sh" _sources "$PORT" "$1"

uid=$(id -u "$OWNER") gid=$(id -g "$OWNER")
sub=$(sed -n "s/^$OWNER:\([0-9]*\):65536$/\1/p" /etc/subuid)
[ -n "$sub" ] && [ "$sub" = "$(sed -n "s/^$OWNER:\([0-9]*\):65536$/\1/p" /etc/subgid)" ] || die "no range of 65536 for $OWNER in /etc/subuid and /etc/subgid"
export uid gid sub W mode=$1 OWNER BASE
unshare --mount --propagation private bash -euc '
	for d in $(findmnt -rno TARGET -t 9p,drvfs | grep "^/mnt/"); do umount -l "$d"; done
	[ ! -d /run/WSL ] || mount -t tmpfs tmpfs /run/WSL	# no way to start Windows programs either
	exec unshare --user --mount --pid --fork --kill-child --owner "$uid:$gid" --setuid 0 --setgid 0 \
		--map-users "0:$uid:1" --map-users "1:$sub:65535" --map-groups "0:$gid:1" --map-groups "1:$sub:65535" \
		env -i PATH="$PATH" HOME=/root LC_ALL=C.UTF-8 OWNER="$OWNER" BASE="$BASE" \
		ZTOS_USER="${ZTOS_USER:-ztos}" ZTOS_PASSWORD="${ZTOS_PASSWORD:-ztos}" \
		ZTOS_HOST="${ZTOS_HOST:-ztos-f62}" ZTOS_ZONE="${ZTOS_ZONE:-UTC}" \
		nice -n 5 bash "$W/build-system-f62.sh" _inside "$mode"'

if [ "$1" = base ]; then
	echo BASE_OK
	exit
fi
IMG=$DIR/root.img
[ -s "$IMG" ] || die "no image"
ls -lsh "$IMG"
echo SYSTEM_OK
