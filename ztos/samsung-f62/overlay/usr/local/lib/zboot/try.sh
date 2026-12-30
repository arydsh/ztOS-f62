# For f62-speed, f62-memory and the others here, which load drivers or allow something that
# might stop the phone.
#
# If a start with them does not last two minutes, the next one goes without them. After
# three such starts in a row they all do, until the note in /var/lib/zboot is removed.
NAME=${0##*/}
ASKED=/etc/ztos/$NAME
FROM=/run/zboot.${NAME#f62-}	# the boot image leaves them there, they fit its kernel only
KEPT=/var/lib/zboot/${NAME#f62-}

say() { echo "zboot| $NAME: $*" > /dev/kmsg; }
said() { dmesg | sed -n "s/^.*zboot| $NAME: //p" | tail -n 1; }
load() { m=$1; shift; insmod "$FROM/$m.ko" "$@" || { say "$m was not loaded"; return 1; }; }
keep() { mkdir -p "${KEPT%/*}"; echo "$*" > $KEPT.new && sync $KEPT.new && mv $KEPT.new $KEPT && sync "${KEPT%/*}"; }

may() {	# may [driver]: may it be loaded? 1: no, and that is fine. 2: no, and that is a fault
	what= n=0
	[ -e $ASKED ] || { say "no $ASKED: nothing is loaded"; return 1; }
	[ -z "${1:-}" ] || [ -e "$FROM/$1.ko" ] || { say "this boot image has no drivers for it"; return 1; }
	[ ! -e $KEPT ] || read -r what n < $KEPT
	case $n in [1-9]) ;; *) n=0 ;; esac
	if [ "$what" = trying ]; then
		keep "failed $n"
		say "the last start with the drivers ended within two minutes: this one goes without"
		return 1
	elif [ $n -ge 3 ]; then
		say "$n starts with the drivers failed: none are loaded until $KEPT is removed"
		return 1
	fi
	keep "trying $((n + 1))" || { say "$KEPT cannot be written: no drivers"; return 2; }
}

good() { ! grep -qs '^trying' $KEPT || { rm -f $KEPT; sync "${KEPT%/*}"; }; }

lasted() {	# what was loaded early has lasted until now: should the phone stop from here on, it is not to blame
	for f in speed memory storage rest battery clock graphics; do /usr/local/sbin/f62-$f good; done
}

made_up() {	# an address nobody else has, the same at each start. In the fourth byte Bluetooth does not take 9e
	set -- $(echo "$NAME $(cat /etc/machine-id)" | sha256sum | sed 's/^\(..\)\(..\)\(..\)\(..\)\(..\).*/\1 \2 \3 \4 \5/')
	printf '02:%s:%s:%02x:%s:%s\n' "$1" "$2" $((0x$3 & 0x7f)) "$4" "$5"
}
