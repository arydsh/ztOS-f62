# Galaxy F62, the image that starts ztOS: sourced by init as /etc/zboot/pre-switch, its
# last step before the installed system takes over.
#
# The guards of the boot image need programs that are gone in a moment, so they stop
# here. The system's own guard, zboot-guards.service, is one of the first things it
# starts. Until then the watchdog runs on, with the longest time it can be given
# (16 bits, about 82 s): should the system not get that far, the phone restarts into
# recovery. The two loops of pre-usb.sh have nothing left to do and stop as well.
#
# The drivers for the processor's speed, the memory's, the parts that rest, the battery, the
# clock, the graphics, Wi-Fi and Bluetooth fit only this kernel, so they come with it. They are left in /run;
# whether they are used is up to the system (f62-speed, f62-memory and so on there).
#
# Adapted from kernel/beyond1lte/pre-switch.sh of github.com/x13alx/ztOS-beyond1lte
# (f7c94c8, GPL-3.0), which came from omonullos-beyondx.

for m in speed memory rest battery clock graphics wifi bluetooth; do
	mkdir -p /run/zboot.$m
	cp /lib/modules/zboot/$m/*.ko /run/zboot.$m/ || log "pre-switch: what is for the $m could not be kept"
done
echo > /proc/sys/kernel/hotplug	# zufs is one of those programs
for p in $WDT_PET_PID $USB_WATCH_PID $SERIAL_SHELL_PID; do kill "$p" 2>/dev/null; done
killall zthermal 2>/dev/null
con=$(devmem 0x10050000 32)
dat=$(devmem 0x10050004 32)
if [ $((con & 0x21)) -eq $((0x21)) ] && [ $((dat)) -gt 0 ]; then
	devmem 0x10050008 32 0xffff
	log "pre-switch: guards stopped, the watchdog waits for the system's: $(devmem 0x10050008 32)"
else
	log "pre-switch: guards stopped; no watchdog of uniLoader's (WTCON $con, WTDAT $dat)"
fi
