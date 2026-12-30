#!/bin/bash
# Build a boot image for the Galaxy F62: uniLoader, Linux and the zboot rescue shell.
#
#   build-boot-f62.sh [variant] kernel          patch and build Linux, its modules and the device tree
#   build-boot-f62.sh [variant] loader          add the startup files, wrap the kernel in uniLoader
#   build-boot-f62.sh [variant] image REF.img   put the loader into a copy of the phone's own boot.img
#
# Without a variant: a test image with no storage driver, so it cannot write to the
# phone. With --storage it can read the internal storage once someone runs /bin/zufs on
# the phone; the kernel itself refuses every command that would change it. With --touch
# it is the plain one plus the touchscreen, which someone has to start with /bin/ztouch.
#
# --ztos is the one that starts ztOS from the USERDATA partition. The kernel then allows
# writes to that partition and to nothing else (initramfs/pre-root.sh); if ztOS is not
# there, it allows none and ends in the rescue shell.
#
# Adapted from scripts/build-boot-b1lte.sh (profile rescue1) of the Galaxy S10
# port, github.com/x13alx/ztOS-beyond1lte f7c94c8 (GPL-3.0).
#
# Run it in WSL. The work happens in ~/ztos-f62, results go to out/ here.
set -euo pipefail
export LC_ALL=C ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-

STORAGE= TOUCH= ZTOS=
case ${1:-} in
--storage) STORAGE=1; shift ;;
--touch) TOUCH=1; shift ;;
--ztos) STORAGE=1 TOUCH=1 ZTOS=1; shift ;;
esac

PORT=$(cd "$(dirname "$0")/.." && pwd)
BASE=${BASE:-$HOME/ztos-f62}
WORK=$BASE/build${STORAGE:+/storage}${TOUCH:+/touch}
OUT=${OUT:-$PORT/out}
NAME=f62-rescue DTS=exynos9825-f62
[ -z "$STORAGE" ] || NAME=f62-storage DTS=exynos9825-f62-storage
[ -z "$TOUCH" ] || NAME=f62-touch DTS=exynos9825-f62-touch
[ -z "$ZTOS" ] || WORK=$BASE/build/ztos-boot NAME=f62-ztos DTS=exynos9825-f62-ztos
JOBS=${JOBS:-20}

KVER=7.3.7
LINUX_TAR=$BASE/dl/linux-$KVER.tar.xz
LINUX_SHA=c4cbb90c12f90d59e49320b9ab0b5e7b7de0c15dd56ede5bc0c81ba16b30e59d	# kernel.org, sha256sums.asc
SRC=$BASE/build/linux-$KVER	# one source tree for all
KOUT=$WORK/linux-$KVER/out-f62

S10=$BASE/src/ztOS-beyond1lte
S10_COMMIT=f7c94c8
UNILOADER=$BASE/src/uniLoader
UNILOADER_COMMIT=e7c9d7ba1bd0d13e4ecf3f962786e10d7d9d0271	# the one tested on the S10
BUSYBOX=${BUSYBOX:-$BASE/build/busybox-arm64}

BOOT_PART_SIZE=61865984		# LineageOS, BoardConfig9825-r.mk
USB_MODS="phy-exynos5-usbdrd.ko dwc3.ko dwc3-exynos.ko"
SPEED_MODS="exynos-mailbox.ko acpm-protocol.ko f62_cpufreq.ko"	# in the order they are loaded, see pre-switch.sh
MEMORY_MOD=f62_memory.ko	# needs the first two as well, and is told by the third
REST_MOD=f62_rest.ko
BATTERY_MOD=f62_battery.ko
CLOCK_MOD=f62_powerchip.ko	# needs the first two of SPEED_MODS
GRAPHICS_MODS="gpu-sched.ko panfrost.ko drm_dma_helper.ko f62_display.ko"
BRCM=drivers/net/wireless/broadcom/brcm80211
WIFI_MODS="pcie-exynos9820.ko cfg80211.ko brcmutil.ko brcmfmac.ko brcmfmac-wcc.ko"
BLUETOOTH_MODS="exynos-usi.ko samsung_tty.ko bluetooth.ko rfcomm.ko bnep.ko btbcm.ko hci_uart.ko"

# Every patch the S10 port applies to all its images, in its order; those for the graphics
# chip are further down. Those for drivers this image does not build change nothing here.
PATCHES="patch-suspend-mpidr patch-i2c-exynos5-late-irq patch-touch-events
	patch-brcmfmac-4375 patch-brcmfmac-ordering patch-pinctrl-exynos9820
	patch-acm-dtr-hangup patch-max77705-rev2 patch-max77693-haptic-plafond
	patch-wdt-exynos9820 patch-cpuidle-s2idle patch-exynos-usi-option
	patch-btbcm-bcm4375 patch-max17042-thermal patch-tmu-exynos9820
	patch-acpm-exynos9820"

die() { echo "build-boot-f62: $*" >&2; exit 1; }

kmake() {	# kmake <target>...: errors on the terminal, the rest in the log
	nice -n 10 make -C "$SRC" O=$KOUT -j"$JOBS" "$@" >> "$WORK/kernel-build.log" 2>&1 || {
		grep -nE '\*\*\*|error:|Error [0-9]|undefined' "$WORK/kernel-build.log" | head -40
		die "make $* failed, see $WORK/kernel-build.log"
	}
}

cfg() { "$SRC/scripts/config" --file "$KOUT/.config" "$@"; }

check_s10() {
	[ "$(git -C "$S10" rev-parse --short=7 HEAD)" = $S10_COMMIT ] || die "$S10 is not at $S10_COMMIT"
}

stage_kernel() {
	check_s10
	if [ ! -d "$SRC" ]; then
		echo "$LINUX_SHA  $LINUX_TAR" | sha256sum -c - || die "wrong checksum for $LINUX_TAR"
		mkdir -p "$BASE/build"
		tar -C "$BASE/build" -xf "$LINUX_TAR"
	fi
	mkdir -p "$KOUT"
	: > "$WORK/kernel-build.log"

	echo "== patches"
	for p in $PATCHES; do
		python3 -I "$S10/scripts/$p.py" "$SRC" >> "$WORK/kernel-build.log" 2>&1 || die "$p failed"
	done
	# The first two change nothing unless their option is on. Those with a folder are the
	# S10 port's: its 0005 is not needed with this Linux.
	while read -r p file mark; do
		case $p in */*) from=$S10/kernel/beyond1lte/$p.patch ;; *) from=$PORT/kernel/$p.patch ;; esac
		grep -q "$mark" "$SRC/$file" ||
			patch -d "$SRC" -p1 -s -F0 < "$from" || die "$p.patch does not apply"
	done <<-END
		ufs-read-only drivers/ufs/core/Kconfig SCSI_UFSHCD_READ_ONLY
		ufs-write-window drivers/ufs/core/Kconfig SCSI_UFSHCD_WRITE_WINDOW
		acpm-knows-txdone drivers/firmware/samsung/exynos-acpm.c knows_txdone
		panfrost/7.3/0001-exynos9820-aarch64-pgtable drivers/gpu/drm/panfrost/panfrost_drv.c exynos9820_data
		panfrost/7.3/0002-pmu-power-check drivers/gpu/drm/panfrost/panfrost_device.h needs_pmu_power_check
		panfrost/7.3/0003-g76-r0p0-ttrx-921 drivers/gpu/drm/panfrost/panfrost_issues.h HW_ISSUE_TTRX_921
		panfrost/7.3/0004-coherency-enable drivers/gpu/drm/panfrost/panfrost_gpu.c GPU_COHERENCY_ENABLE,
		panfrost/7.3/0006-dry drivers/gpu/drm/panfrost/panfrost_gpu.c panfrost_gpu_dry_report
		panfrost-g76-r1p0 drivers/gpu/drm/panfrost/panfrost_issues.h hw_issues_g76_r1p0
		panfrost-slots drivers/gpu/drm/panfrost/panfrost_gpu.c ARRAY_SIZE(pfdev->features.js_features)
		panfrost-tells-memory drivers/gpu/drm/panfrost/panfrost_device.c tell_f62_memory
		brcmfmac-4375-module $BRCM/brcmfmac/pcie.c brcmf_pcie_read_module
	END

	echo "== device tree"
	E=$SRC/arch/arm64/boot/dts/exynos
	for f in "$S10"/kernel/beyond1lte/exynos9820{,-beyond1lte-pcie,-beyond1lte-bt}.dtsi "$PORT"/kernel/exynos9825-f62*.dts; do
		cmp -s "$f" "$E/${f##*/}" || cp "$f" "$E/"	# the other images' builds see no change
	done
	grep -q "$DTS.dtb" "$E/Makefile" ||
		echo "dtb-\$(CONFIG_ARCH_EXYNOS) += $DTS.dtb" >> "$E/Makefile"

	echo "== configuration"
	cp "$PORT/kernel/f62_rescue_defconfig" "$PORT/kernel/f62_storage.config" "$PORT/kernel/f62_ztos.config" "$SRC/arch/arm64/configs/"
	kmake f62_rescue_defconfig ${STORAGE:+f62_storage.config} ${ZTOS:+f62_ztos.config}
	check_config

	echo "== kernel, modules, device tree ($JOBS jobs)"
	export KBUILD_BUILD_USER=ztos KBUILD_BUILD_HOST=f62 KBUILD_BUILD_VERSION=1
	kmake Image
	# Linux's own drivers all at once: each time some are made, Module.symvers has the symbols of just
	# these, and the ones below and the tests look them up there
	local own="drivers/phy/samsung/phy-exynos5-usbdrd.ko drivers/usb/dwc3/dwc3.ko drivers/usb/dwc3/dwc3-exynos.ko
		drivers/i2c/busses/i2c-exynos5.ko"
	[ -z "$ZTOS" ] || own="$own drivers/mailbox/exynos-mailbox.ko drivers/firmware/samsung/acpm-protocol.ko
		drivers/gpu/drm/scheduler/gpu-sched.ko drivers/gpu/drm/panfrost/panfrost.ko drivers/gpu/drm/drm_dma_helper.ko
		net/wireless/cfg80211.ko $BRCM/brcmutil/brcmutil.ko $BRCM/brcmfmac/brcmfmac.ko $BRCM/brcmfmac/wcc/brcmfmac-wcc.ko
		drivers/soc/samsung/exynos-usi.ko drivers/tty/serial/samsung_tty.ko
		net/bluetooth/bluetooth.ko net/bluetooth/rfcomm/rfcomm.ko net/bluetooth/bnep/bnep.ko
		drivers/bluetooth/btbcm.ko drivers/bluetooth/hci_uart.ko"
	kmake $own
	[ -z "$STORAGE" ] || build_module "$S10/kernel/beyond1lte/ufs" ufs-exynos9820
	if [ -n "$ZTOS" ]; then
		build_module "$PORT/kernel/cpufreq" f62_cpufreq	# and f62_memory
		build_module "$PORT/kernel/rest" f62_rest
		build_module "$PORT/kernel/battery" f62_battery
		build_module "$PORT/kernel/powerchip" f62_powerchip
		build_module "$PORT/kernel/display" f62_display
		build_module "$S10/kernel/beyond1lte/pcie" pcie-exynos9820
	fi
	kmake exynos/$DTS.dtb
	ls -l "$KOUT/arch/arm64/boot/Image" "$KOUT/arch/arm64/boot/dts/exynos/$DTS.dtb"
	echo KERNEL_OK
}

# Drivers from outside the kernel's sources: those of the storage controller and the PCI
# port are the S10 port's, each with a patch in ../kernel. Those for the processor's speed,
# the memory's, the parts that rest, the battery, the clock and the screen are this port's.
build_module() {	# build_module <folder> <name>
	local m=$WORK/module-$2
	rm -rf "${m:?}"
	cp -r "$1" "$m"
	[ ! -e "$PORT/kernel/$2.patch" ] || patch -s -d "$m" -p1 < "$PORT/kernel/$2.patch"
	kmake M="$m" modules	# stops if it needs something this kernel lacks
	ls -l "$m/$2.ko"
}

# The promise the images make: no driver that can write to the phone's power
# chips, and none that can reach its storage. With --storage and --ztos: only the
# four for the internal one, together with the guard.
check_config() {
	local c=$KOUT/.config bad ufs= s
	bad=$(grep -E '^CONFIG_(SCSI|MMC|BLK_DEV_SD|SCSI_UFSHCD|SCSI_UFSHCD_PLATFORM|SCSI_UFSHCD_PCI|SCSI_UFS_[A-Z0-9_]+|RPMB|USB_STORAGE|USB_F_MASS_STORAGE|USB_CONFIGFS_MASS_STORAGE|MTD|ATA|BLK_DEV_NVME|VIRTIO_BLK|BLK_DEV_BSG|CHR_DEV_SG|CHR_DEV_ST|BLK_DEV_SR|MFD_SEC_CORE|MFD_SEC_I2C|MFD_SEC_ACPM|REGULATOR_S2MPS11|CHARGER_MAX77705|MODVERSIONS|STRICT_DEVMEM)=[ym]' "$c" || true)
	if [ -n "$STORAGE" ]; then
		bad=$(grep -vxE 'CONFIG_(SCSI|BLK_DEV_SD|SCSI_UFSHCD|SCSI_UFSHCD_PLATFORM)=y' <<< "$bad" || true)
		ufs="SCSI BLK_DEV_SD SCSI_UFSHCD SCSI_UFSHCD_PLATFORM SCSI_UFSHCD_READ_ONLY UEVENT_HELPER IKCONFIG_PROC"
	fi
	[ -z "$bad" ] || die "not allowed in this image: $bad"
	for s in CMDLINE_FORCE INITRAMFS_FORCE DRM_SIMPLEDRM FRAMEBUFFER_CONSOLE DEVMEM PSTORE_RAM \
		USB_CONFIGFS_NCM USB_CONFIGFS_ACM I2C_CHARDEV PINCTRL_EXYNOS $ufs; do
		grep -qx "CONFIG_$s=y" "$c" || die "CONFIG_$s is not built in"
	done
	if [ -n "$ZTOS" ]; then	# each as it was asked for: most would otherwise be silently left out
		bad=$(grep '^CONFIG_' "$PORT/kernel/f62_ztos.config" | grep -vxFf "$c" || true)
		[ -z "$bad" ] || die "not as f62_ztos.config has it: $bad"
	else
		! grep -q '^CONFIG_SCSI_UFSHCD_WRITE_WINDOW=y' "$c" || die "a test image must not be able to write"
	fi
}

stage_loader() {
	check_s10
	[ -x "$BUSYBOX" ] || die "no busybox at $BUSYBOX (fetch it with $S10/scripts/fetch-busybox.py $BUSYBOX)"
	[ -f "$KOUT/arch/arm64/boot/Image" ] || die "run the kernel stage first"

	echo "== startup files"
	local st=$WORK/initramfs d=$S10/kernel/beyond1lte m
	rm -rf "${st:?}"
	mkdir -p "$st"
	cp "$PORT/initramfs/pre-usb.sh" "$PORT/initramfs/wdt-pet.sh" "$d/initramfs/init" \
		"$d/zthermal.sh" "$d/ztemp.sh" "$BUSYBOX" "$st/"
	for m in $USB_MODS i2c-exynos5.ko; do
		cp "$KOUT/$(cd "$KOUT" && find drivers -name "$m")" "$st/$m"
	done
	[ -z "$STORAGE" ] || cp "$PORT/initramfs/zufs.sh" "$WORK/module-ufs-exynos9820/ufs-exynos9820.ko" "$st/"
	if [ -n "$TOUCH" ]; then
		cp "$PORT/initramfs/pre-usb-touch.sh" "$PORT/initramfs/zpower.sh" "$PORT/initramfs/ztouch.sh" "$st/"
		"${CROSS_COMPILE}gcc" -static -s -O2 -Wall -Wextra -Werror -o "$st/ztouchtest" "$PORT/initramfs/ztouchtest.c"
	fi
	local early=early
	if [ -n "$ZTOS" ]; then
		cp "$PORT/initramfs/early-ztos.sh" "$PORT/initramfs/pre-root.sh" "$PORT/initramfs/pre-switch.sh" "$st/"
		cp "$KOUT/drivers/mailbox/exynos-mailbox.ko" "$KOUT/drivers/firmware/samsung/acpm-protocol.ko" \
			"$WORK/module-f62_cpufreq/f62_cpufreq.ko" "$WORK/module-f62_cpufreq/$MEMORY_MOD" "$WORK/module-f62_battery/$BATTERY_MOD" \
			"$WORK/module-f62_powerchip/$CLOCK_MOD" "$WORK/module-f62_rest/$REST_MOD" "$st/"
		m=$KOUT/drivers/gpu/drm
		cp "$m/scheduler/gpu-sched.ko" "$m/panfrost/panfrost.ko" "$m/drm_dma_helper.ko" "$WORK/module-f62_display/f62_display.ko" "$st/"
		cp "$WORK/module-pcie-exynos9820/pcie-exynos9820.ko" "$st/"
		for m in $WIFI_MODS $BLUETOOTH_MODS; do
			[ -e "$st/$m" ] || cp "$KOUT/$(cd "$KOUT" && find drivers net -name "$m")" "$st/"
		done
		early=wdt-pet	# early-ztos.sh goes first and calls it
	fi
	"${CROSS_COMPILE}strip" --strip-debug "$st"/*.ko
	printf '%s\n' $USB_MODS > "$st/order"	# i2c-exynos5 is loaded by pre-usb.sh, once checked
	cat > "$st/list" <<-EOF
		dir /bin 0755 0 0
		dir /dev 0755 0 0
		dir /proc 0755 0 0
		dir /sys 0755 0 0
		dir /run 0755 0 0
		dir /tmp 1777 0 0
		dir /etc 0755 0 0
		dir /etc/zboot 0755 0 0
		dir /newroot 0755 0 0
		dir /lib 0755 0 0
		dir /lib/modules 0755 0 0
		dir /lib/modules/zboot 0755 0 0
		nod /dev/console 0600 0 0 c 5 1
		nod /dev/null 0666 0 0 c 1 3
		nod /dev/kmsg 0600 0 0 c 1 11
		file /bin/busybox $st/$(basename "$BUSYBOX") 0755 0 0
		slink /bin/sh busybox 0777 0 0
		file /init $st/init 0755 0 0
		file /etc/zboot/$early $st/wdt-pet.sh 0644 0 0
		file /etc/zboot/pre-usb${TOUCH:+-common} $st/pre-usb.sh 0644 0 0
		file /bin/ztemp $st/ztemp.sh 0755 0 0
		file /bin/zthermal $st/zthermal.sh 0755 0 0
		file /lib/modules/zboot/order $st/order 0644 0 0
	EOF
	for m in $USB_MODS i2c-exynos5.ko; do
		echo "file /lib/modules/zboot/$m $st/$m 0644 0 0" >> "$st/list"
	done
	[ -z "$STORAGE" ] || cat >> "$st/list" <<-EOF
		file /bin/zufs $st/zufs.sh 0755 0 0
		file /lib/modules/zboot/ufs-exynos9820.ko $st/ufs-exynos9820.ko 0644 0 0
	EOF
	[ -z "$TOUCH" ] || cat >> "$st/list" <<-EOF
		file /etc/zboot/pre-usb $st/pre-usb-touch.sh 0644 0 0
		file /bin/zpower $st/zpower.sh 0755 0 0
		file /bin/ztouch $st/ztouch.sh 0755 0 0
		file /bin/ztouchtest $st/ztouchtest 0755 0 0
	EOF
	[ -z "$ZTOS" ] || cat >> "$st/list" <<-EOF
		file /etc/zboot/early $st/early-ztos.sh 0644 0 0
		file /etc/zboot/pre-root $st/pre-root.sh 0644 0 0
		file /etc/zboot/pre-switch $st/pre-switch.sh 0644 0 0
	EOF
	[ -z "$ZTOS" ] || while read -r kind mods; do
		echo "dir /lib/modules/zboot/$kind 0755 0 0"
		for m in $mods; do echo "file /lib/modules/zboot/$kind/$m $st/$m 0644 0 0"; done
	done >> "$st/list" <<-EOF
		speed $SPEED_MODS
		memory $MEMORY_MOD
		rest $REST_MOD
		battery $BATTERY_MOD
		clock $CLOCK_MOD
		graphics $GRAPHICS_MODS
		wifi $WIFI_MODS
		bluetooth $BLUETOOTH_MODS
	EOF

	echo "== kernel with the startup files inside"
	: > "$WORK/kernel-build.log"
	cfg --set-str INITRAMFS_SOURCE "$st/list"
	kmake olddefconfig
	check_config
	export KBUILD_BUILD_USER=ztos KBUILD_BUILD_HOST=f62 KBUILD_BUILD_VERSION=1
	kmake Image exynos/$DTS.dtb

	build_uniloader "$KOUT/arch/arm64/boot/Image" "$KOUT/arch/arm64/boot/dts/exynos/$DTS.dtb"
	echo LOADER_OK
}

build_uniloader() {	# build_uniloader <Image> <dtb>
	echo "== uniLoader"
	local st=$WORK/uniloader-stage
	rm -rf "${st:?}"
	mkdir -p "$st"
	git -C "$UNILOADER" archive $UNILOADER_COMMIT | tar -C "$st" -xf -
	for p in "$PORT"/uniloader/*.patch; do patch -d "$st" -p1 -s -F0 < "$p" || die "$p does not apply"; done
	mkdir -p "$st/blob"
	cp "$1" "$st/blob/Image"
	cp "$2" "$st/blob/dtb"
	printf '' | gzip -n > "$st/blob/ramdisk"	# empty: the kernel carries its own
	{
		make -C "$st" ARCH=aarch64 f62_defconfig &&
		make -C "$st" ARCH=aarch64 -j"$JOBS"
	} > "$WORK/uniloader-build.log" 2>&1 || { tail -n 30 "$WORK/uniloader-build.log"; die "uniLoader failed"; }
	ls -l "$st/uniLoader"
}

stage_image() {	# stage_image <the phone's boot.img>
	local ref=$1 img=$OUT/$NAME.img
	[ -f "$ref" ] || die "the boot.img read from the phone is needed: $0 image REF.img"
	[ -f "$WORK/uniloader-stage/uniLoader" ] || die "run the loader stage first"
	mkdir -p "$OUT"
	python3 -I "$PORT/scripts/mkboot-v2.py" --ref "$ref" --kernel "$WORK/uniloader-stage/uniLoader" -o "$img.tmp"
	[ "$(stat -c %s "$img.tmp")" -le $BOOT_PART_SIZE ] || die "the image does not fit the BOOT partition"
	local variant=${STORAGE:+--storage}${TOUCH:+--touch}
	[ -z "$ZTOS" ] || variant=--ztos
	python3 -I "$PORT/scripts/check-boot-f62.py" $variant --image "$img.tmp" --ref "$ref" --work "$WORK" --port "$PORT"
	mv "$img.tmp" "$img"
	cp "$KOUT/.config" "$OUT/$NAME.config"
	cp "$KOUT/arch/arm64/boot/dts/exynos/$DTS.dtb" "$OUT/$NAME.dtb"
	(cd "$OUT" && sha256sum "$NAME.img" | tee "$NAME.img.sha256")
	echo IMAGE_OK
}

case ${1:-} in
kernel) stage_kernel ;;
loader) stage_loader ;;
image) stage_image "${2:-}" ;;
*) sed -n '2,17s/^# \{0,1\}//p' "$0"; exit 2 ;;
esac
