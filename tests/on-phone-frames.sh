# How smoothly does ztOS move on the phone? About 20 seconds, on the phone itself:
#
#   scripts\ztos-on-phone.ps1 -Script f62-port\tests\on-phone-frames.sh
#
# It wakes the screen, unlocks it, swipes like a finger (written to the touchscreen's own
# event device) and has ztMETRO record when each frame was drawn. Nobody should touch the
# phone meanwhile. In December 2026: 21 a second with the clocks the bootloader leaves, 28 with
# the speed control, 60 with the graphics chip.
export LC_ALL=C
CTL=$(ls /run/user/*/ztmetro.ctl 2> /dev/null | head -n 1)
[ -p "$CTL" ] || { echo "ztMETRO is not running"; exit 1; }
CTL=$CTL exec python3 - <<'PY'
import glob, os, struct, sys, time

LOG = "/tmp/zt-frametrace.log"
name = lambda e: open(f"/sys/class/input/{e}/device/name").read().strip()
events = {name(e): e for e in os.listdir("/sys/class/input") if e.startswith("event")}
keys, touch = (os.open("/dev/input/" + events[n], os.O_WRONLY) for n in ("gpio-keys", "s6sy761"))
finger = 3000


def send(device, *what):
    os.write(device, b"".join(struct.pack("llHHi", 0, 0, *w) for w in what + ((0, 0, 0),)))


def at(x, y):  # in pixels; the touchscreen counts to 4095 both ways
    x, y = round(x * 4095 / 1079), round(y * 4095 / 2399)
    return (3, 0x35, x), (3, 0x36, y), (3, 0, x), (3, 1, y)


def swipe(x0, y0, x1, y1, ms, rest):
    global finger
    finger += 1
    send(touch, (3, 0x2F, 0), (3, 0x39, finger), *at(x0, y0), (3, 0x30, 40), (1, 330, 1))
    steps, begin = max(1, round(ms / 8.3)), time.monotonic()  # 120 reports a second, as the chip
    for i in range(1, steps + 1):
        time.sleep(max(0, begin + i * ms / steps / 1000 - time.monotonic()))
        send(touch, *at(x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps))
    send(touch, (3, 0x39, -1), (1, 330, 0))
    time.sleep(rest)


def tell(text):
    with open(os.environ["CTL"], "w") as f:
        f.write(text + "\n")


if "Off" in open(glob.glob("/sys/class/drm/card*-*/dpms")[0]).read():
    send(keys, (1, 116, 1))
    time.sleep(0.08)
    send(keys, (1, 116, 0))
    time.sleep(1.5)
swipe(540, 2000, 540, 700, 220, 4)  # unlock; after a start ztOS shows its logo first
tell("frametrace 60000")
marks = []
for what, *how in (
    ("to the app list", 900, 1300, 150, 1300, 200, 1.4),
    ("scrolling the list", 540, 1900, 540, 700, 300, 1.4),
    ("and back up", 540, 700, 540, 1900, 300, 1.4),
    ("back to the start screen", 150, 1300, 900, 1300, 200, 1.4),
    ("pulling down the shade", 540, 10, 540, 1500, 350, 1.4),
    (None, 540, 2300, 540, 300, 300, 1.0),
):
    marks.append((time.clock_gettime(time.CLOCK_MONOTONIC) * 1000, what))
    swipe(*how)
tell("frametrace 1")  # it is written out with the first frame after its time
swipe(540, 1900, 540, 1500, 200, 1)

# "fev": it is asked for a frame, "frame": it draws one. Asked twice, it had nothing to draw the first
# time: what lies between two such frames is a rest, not a frame that is late
frames, asked = [], 0
for r in (line.split() for line in open(LOG, errors="replace")):
    if r and r[0] == "fev":
        asked += 1
    elif len(r) >= 9 and r[0] == "frame":
        frames.append((*map(float, r[1:5]), asked > 1))
        asked = 0
total, late = [0, 0.0], []
for (a, what), (b, _) in zip(marks, marks[1:]):
    part = [f for f in frames if a <= f[0] < b]
    gaps = sorted(y[0] - x[0] for x, y in zip(part, part[1:]) if not y[4])
    late += [g for g in gaps if g > 25]
    if len(gaps) < 3:
        print(f"{what:26} only {len(part)} frames")
        continue
    total[0] += len(gaps)
    total[1] += sum(gaps)
    print(f"{what:26} {1000 * len(gaps) / sum(gaps):5.1f} frames a second, 95 % within {gaps[int(len(gaps) * 0.95)]:3.0f} ms, "
          f"drawn in {sum(f[1] + f[2] for f in part) / len(part):3.0f} ms")
if not total[0]:
    sys.exit("FRAMES_FAILED: nothing moved")
print(f"{'all together':26} {1000 * total[0] / total[1]:5.1f} frames a second, " + (f"{len(late)} of {total[0]} later than 25 ms, the slowest after {max(late):.0f}" if late else f"none of {total[0]} late"))
print("FRAMES_OK")
PY
