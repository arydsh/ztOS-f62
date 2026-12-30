#!/bin/bash
# Every test that needs no phone, about eight minutes. Run it in WSL once everything is
# built (see ../README.md); it uses the images in ../out and the build in ~/ztos-f62.
# Four are left out, they rehearse the on-phone-*.sh and .py and take two to four minutes each:
# "test-system.py trial", "trial-battery", "trial-graphics" and "trial-both". Two at a time are fine.
#
#   tests/run-all.sh            all of them
#   tests/run-all.sh parts      all but the whole system; does not need the system image
#   tests/run-all.sh system     only the whole system
#
# One line for each test. What each of them said is in ~/ztos-f62/test/log afterwards.
# The whole system comes last, on two emulated phones and with nothing else beside them, because
# it is tapped and timed like a phone. The second one has the chip for Wi-Fi and Bluetooth.
#
# Settings: BASE (~/ztos-f62), REF (LineageOS's boot image), WINTMP (a Windows folder for
# the temporary files of the tests that run in PowerShell).
set -uo pipefail
what=${1:-all}
case $what in all | parts | system) ;; *) echo "run-all.sh [parts | system]" >&2; exit 2 ;; esac
T=$(cd "$(dirname "$0")" && pwd)
PORT=${T%/*}
BASE=${BASE:-$HOME/ztos-f62}
REF=${REF:-$PORT/../phone-files/boot-lineageos.img}
WINTMP=${WINTMP:-$(powershell.exe -NoProfile -Command '[IO.Path]::GetTempPath()' < /dev/null | tr -d '\r')}
LOG=$BASE/test/log/$what
failed=()
rm -rf "$LOG"
mkdir -p "$LOG"

start() {	# start <name> <command>...
	local name=$1
	shift
	names+=("$name")
	("$@" > "$LOG/$name" 2>&1 < /dev/null; echo $? > "$LOG/$name.code") &
}

windows() {	# windows <name> <script>
	start "$1" powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$(wslpath -w "$WINDOWS/$2")" -Work "${WINTMP%\\}\\f62-$1-$$"
}

results() {
	local name code last
	wait
	for name in "${names[@]}"; do
		code=$(cat "$LOG/$name.code" 2>/dev/null || echo '?')
		last=$(tr -d '\r' < "$LOG/$name" | grep -oE '^[A-Z_]+_OK\b' | tail -n 1)
		if [ "$code" = 0 ] && [ -n "$last" ]; then
			echo "ok     $name: $(grep -cE '^ *ok' "$LOG/$name") checks"
		else
			echo "FAIL   $name (exit code $code), see $LOG/$name"
			grep -E '^ *FAIL|FAILED|STOP' "$LOG/$name" | head -n 5 | sed 's/^/       /'
			failed+=("$name")
		fi
	done
	names=()
}

# From WSL's own disk: when many tests read from the Windows drive at the same time, a read can
# fail with "Cannot allocate memory"
COPY=$(mktemp -d "$BASE/test/images.XXXXXX")
trap 'rm -rf "$COPY"' EXIT
WINDOWS=$T OUT=$PORT/out
mkdir "$COPY/port"
for d in "$PORT"/*/; do [ "$d" = "$OUT/" ] || cp -r "$d" "$COPY/port/"; done
PORT=$COPY/port T=$COPY/port/tests

names=()
if [ $what != system ]; then
# These two first and alone. The cases of the one have a few seconds each, too few while every
# processor is busy; the other counts pictures that come 1/60 s late
start startup bash "$T/test-startup.sh"
start emulator-graphics python3 -I "$T/run-emulator.py" --qemu "$BASE/qemu/root" --work "$BASE/build/ztos-boot" --out "$BASE/test/emulator-graphics" --graphics
wait
cp "$REF" "$COPY/ref.img"
cp "$OUT"/f62-{rescue,storage,touch,ztos}.img "$COPY/"
for image in rescue storage touch ztos; do
	option=--$image
	[ $image != rescue ] || option=
	start "checker-$image" bash "$T/test-checker.sh" $option "$COPY/f62-$image.img" "$COPY/ref.img"
done
start packer python3 -I "$T/test-packer.py"
start power bash "$T/test-power.sh"
start root bash "$T/test-root.sh"
start guard bash "$T/test-guard.sh"
start speed bash "$T/test-speed.sh"
start charge bash "$T/test-charge.sh"
start memory bash "$T/test-memory.sh"
start clock bash "$T/test-clock.sh"
start graphics bash "$T/test-graphics.sh"
start radio bash "$T/test-radio.sh"
start storage python3 -I "$T/test-storage.py" --base "$BASE" --port "$PORT" --out "$BASE/test/storage"
start emulator python3 -I "$T/run-emulator.py" --qemu "$BASE/qemu/root" --work "$BASE/build/ztos-boot" --out "$BASE/test/emulator-ztos" --ztos
start emulator-speed python3 -I "$T/run-emulator.py" --qemu "$BASE/qemu/root" --work "$BASE/build/ztos-boot" --out "$BASE/test/emulator-speed" --speed
start emulator-memory python3 -I "$T/run-emulator.py" --qemu "$BASE/qemu/root" --work "$BASE/build/ztos-boot" --out "$BASE/test/emulator-memory" --memory
start emulator-battery python3 -I "$T/run-emulator.py" --qemu "$BASE/qemu/root" --work "$BASE/build/ztos-boot" --out "$BASE/test/emulator-battery" --battery
start phone-check python3 -I "$T/test-system.py" --base "$BASE" --port "$PORT" --out "$BASE/test/check" check-script
windows boot-tool test-flash-tool.ps1
windows system-tool test-system-tool.ps1
windows shell-tool test-rescue-shell.ps1
windows storage-tool test-phone-check.ps1
windows touch-tool test-touch-check.ps1
windows ztos-tool test-ztos-tool.ps1
results
fi
if [ $what != parts ]; then
start system python3 -I "$T/test-system.py" --base "$BASE" --port "$PORT" --out "$BASE/test/system" all
start system-radio python3 -I "$T/test-system.py" --base "$BASE" --port "$PORT" --out "$BASE/test/radio" radio
results
fi

[ ${#failed[@]} = 0 ] && echo ALL_OK || { echo "ALL_FAILED: ${failed[*]}"; exit 1; }
