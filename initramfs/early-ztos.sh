# Galaxy F62, the image that starts ztOS: sourced by init as /etc/zboot/early, in place
# of wdt-pet.sh, which follows as it is.
#
# That one keeps the watchdog quiet until the phone is switched off. Here the installed
# system takes over from it, so pre-switch.sh has to know which process to stop:
# zboot.wdt=ztos on the command line leaves the start to this file.

. /etc/zboot/wdt-pet

WDT_PET_PID=
[ "$(arg zboot.wdt)" = ztos ] && wdt_pet && WDT_PET_PID=$!
