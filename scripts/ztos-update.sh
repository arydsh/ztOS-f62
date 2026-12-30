#!/bin/sh
# Bring the F62's own files in the ztOS that is on the phone up to date, without writing the
# whole system anew. Run there as root, with what pack-update.sh made next to it:
#
#   sh ztos-update.sh look    what would change
#   sh ztos-update.sh write   change it. What was there before is kept in /var/lib/zboot/before
#   sh ztos-update.sh back    put that back
#
# Settings that are there already stay as they are (/etc/ztos/f62-*). All of it counts from the
# next start on. The start image, with the kernel and its drivers, is another matter: BOOT is
# written in recovery (flash-boot.ps1).
HERE=$(cd "$(dirname "$0")" && pwd)
NEW=/run/ztos-update
BEFORE=/var/lib/zboot/before
OLD_UNITS="f62-speed-good.timer f62-speed-good.service"	# what f62-good was called at first
SHARED=etc/bluetooth/main.conf	# ztOS has one of its own, and so has a package: ztOS's stays
set -e

die() { echo "STOP: $*"; exit 1; }
[ "$(id -u)" = 0 ] || die "it has to run as root"
grep -qs 'SM-E625F\|Galaxy F62' /proc/device-tree/model || die "this is not a Galaxy F62: $(cat /proc/device-tree/model)"
verb=${1:-}
case $verb in look | write | back) ;; *) sed -n '5,7s/^# \{0,1\}//p' "$0"; exit 2 ;; esac

if [ $verb = back ]; then
	[ -e $BEFORE/files ] || die "nothing is kept in $BEFORE"
	systemctl disable $(cat $BEFORE/units) 2> /dev/null || true
	[ ! -s $BEFORE/packages ] || pacman -R --noconfirm $(cat $BEFORE/packages) > $BEFORE/said 2>&1 || { tail -n 5 $BEFORE/said; die "the packages were not removed"; }
	[ ! -e $BEFORE/root/$SHARED ] || { cp -p $BEFORE/root/$SHARED /$SHARED && rm -f /$SHARED.pacnew /$SHARED.pacsave; }
	while read -r state f; do
		if [ "$state" = none ]; then rm -f "/$f"; else cp -p "$BEFORE/root/$f" "/$f.new" && mv "/$f.new" "/$f"; fi
	done < $BEFORE/files
	systemctl daemon-reload
	systemctl enable $(cat $BEFORE/enabled) 2> /dev/null
	rm -rf $BEFORE
	sync
	echo UPDATE_BACK_OK
	exit
fi

rm -rf $NEW
mkdir -p $NEW/root
tar -C $NEW --warning=no-timestamp -xzf "$HERE/ztos-update.tgz"	# the phone's clock is usually slow
tar -C $NEW/root --warning=no-timestamp -xf $NEW/files.tar
units=$(cat $NEW/units)
while read -r f; do
	if [ ! -e "/$f" ]; then
		echo "none $f"
	elif ! cmp -s "/$f" "$NEW/root/$f"; then
		case $f in etc/ztos/f62-*) echo "stays $f" ;; *) echo "other $f" ;; esac
	fi
done < $NEW/files > $NEW/changes
for u in $OLD_UNITS; do [ ! -e /etc/systemd/system/$u ] || echo "gone etc/systemd/system/$u" >> $NEW/changes; done
off=$(for u in $units; do systemctl is-enabled --quiet "$u" 2> /dev/null || echo "$u"; done | xargs)
sed 's/^none /new      /; s/^other /changes  /; s/^gone /goes     /; s/^stays /stays    your setting in /' $NEW/changes
packages=
for p in $NEW/packages/*; do
	[ "$(pacman -Q "$(pacman -Qpq "$p")" 2> /dev/null)" = "$(pacman -Qp "$p")" ] || packages="$packages $p"
done
[ -z "$packages" ] || pacman -Qp $packages | sed 's/^/package  /'
[ -z "$off" ] || echo "will be started with the system: $off"
[ -s $NEW/changes ] || [ -n "$off$packages" ] || echo "it is up to date"

if [ $verb = write ] && { grep -qv '^stays ' $NEW/changes || [ -n "$off$packages" ]; }; then
	rm -rf $BEFORE.new
	mkdir -p $BEFORE.new/root
	for p in $packages; do pacman -Q "$(pacman -Qpq "$p")" > /dev/null 2>&1 || pacman -Qpq "$p"; done > $BEFORE.new/packages
	grep -v '^stays ' $NEW/changes > $BEFORE.new/files || true
	for u in $units $OLD_UNITS; do ! systemctl is-enabled --quiet "$u" 2> /dev/null || echo "$u"; done > $BEFORE.new/enabled
	echo "$units" > $BEFORE.new/units
	while read -r state f; do
		[ "$state" = none ] || (cd / && cp -p --parents "$f" $BEFORE.new/root/)
	done < $BEFORE.new/files
	[ -z "$packages" ] || [ ! -e /$SHARED ] || (cd / && cp -p --parents $SHARED $BEFORE.new/root/)
	rm -rf $BEFORE
	mv $BEFORE.new $BEFORE
	sync
	[ -z "$packages" ] || pacman -U --noconfirm --overwrite $SHARED $packages > $NEW/said 2>&1 || { tail -n 5 $NEW/said; die "the packages were not installed"; }
	systemctl disable $OLD_UNITS 2> /dev/null || true
	while read -r state f; do
		if [ "$state" = gone ]; then rm -f "/$f"; continue; fi
		mkdir -p "/${f%/*}"
		cp --preserve=mode,ownership "$NEW/root/$f" "/$f.new"
		mv "/$f.new" "/$f"
	done < $BEFORE/files
	systemctl daemon-reload
	systemctl enable $units 2> /dev/null
	sync
	while read -r state f; do
		[ "$state" = gone ] || cmp "/$f" "$NEW/root/$f"
	done < $BEFORE/files
	for u in $units; do systemctl is-enabled --quiet "$u" || die "$u is not started with the system"; done
fi
rm -rf $NEW
echo "UPDATE_$(echo $verb | tr a-z A-Z)_OK"
