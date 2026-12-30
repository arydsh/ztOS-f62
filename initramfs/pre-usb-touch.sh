# Galaxy F62, touch test image: sourced by init as /etc/zboot/pre-usb, in place
# of pre-usb.sh, which follows as it is.
#
# pre-usb.sh loads the I2C driver for the USB switch. That driver would take the
# touchscreen's bus as well, which nobody has set up yet. With another driver's
# name in driver_override it leaves the bus alone until the touch script clears it.
HOLD=/sys/bus/platform/devices/104b0000.i2c/driver_override
echo held-back > $HOLD
log "touch: driver allowed on its bus: $(cat $HOLD)"

. /etc/zboot/pre-usb-common
