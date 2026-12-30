// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * ztouchtest: show on the Galaxy F62's screen what its touchscreen reports.
 *
 *   ztouchtest [seconds]
 *
 * Draws five squares: one near each corner, one in the middle. The white one is
 * wanted: it turns green once a finger is in it, and the next one turns white. A
 * finger anywhere else changes nothing, so a touchscreen that is mirrored or
 * turned round does not get through by touching all corners. Every finger leaves
 * a trail in a colour of its own.
 *
 * It ends when all squares are green, two fingers were on the screen together
 * and nothing has happened for 3 s, or after <seconds> (60). Then the text comes
 * back, and it prints what it counted. TOUCH_OK needs all of the above, and every
 * finger that came down has to have gone up again.
 */
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <linux/fb.h>
#include <linux/input.h>
#include <linux/kd.h>
#include <sys/ioctl.h>

#define DRIVER	"s6sy761"
#define FINGERS	16
#define SIDE	200	/* of a square */
#define DOT	24
#define GREY	0xff303030
#define WHITE	0xffffffff
#define GREEN	0xff00c000

static const uint32_t trail[] = { 0xffff4040, 0xff40a0ff, 0xffffd020, 0xffff60ff, 0xff40ffff };

static int fb;
static struct fb_var_screeninfo var;
static struct fb_fix_screeninfo fix;
static struct { int x, y; } square[5];
static int hits;	/* so many are green, and the next one is wanted */
static struct { int down, new, x, y; } finger[FINGERS];
static volatile sig_atomic_t stopped;

static void stop(int sig)
{
	(void)sig;
	stopped = 1;
}

static double now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static void box(int x, int y, int w, int h, uint32_t colour)
{
	static uint32_t row[4096];
	int i;

	if (x < 0)
		w += x, x = 0;
	if (y < 0)
		h += y, y = 0;
	if (x + w > (int)var.xres)
		w = var.xres - x;
	if (y + h > (int)var.yres)
		h = var.yres - y;
	for (i = 0; i < w; i++)
		row[i] = colour;
	for (; w > 0 && h > 0; y++, h--)
		if (pwrite(fb, row, w * 4, (off_t)y * fix.line_length + x * 4) < 0)
			return;
}

static void draw_square(int i)
{
	box(square[i].x, square[i].y, SIDE, SIDE, i < hits ? GREEN : WHITE);
	if (i > hits)
		box(square[i].x + 6, square[i].y + 6, SIDE - 12, SIDE - 12, GREY);
}

/* a finger is at x, y: is that in the square that is wanted? */
static int hit(int x, int y)
{
	if (hits == 5 || x < square[hits].x || x >= square[hits].x + SIDE ||
	    y < square[hits].y || y >= square[hits].y + SIDE)
		return 0;
	hits++;
	draw_square(hits - 1);
	if (hits < 5)
		draw_square(hits);
	return 1;
}

static int open_touch(void)
{
	char path[32], name[64];
	int i, fd;

	for (i = 0; i < 32; i++) {
		snprintf(path, sizeof(path), "/dev/input/event%d", i);
		fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
		if (fd < 0)
			continue;
		if (ioctl(fd, EVIOCGNAME(sizeof(name)), name) >= 0 && !strcmp(name, DRIVER)) {
			printf("reading %s\n", path);
			return fd;
		}
		close(fd);
	}
	return -1;
}

/* the kernel only reports changes: where is each finger now, or where was it last? */
static int first_state(int in)
{
	struct { uint32_t code; int32_t value[FINGERS]; } mt = { .code = ABS_MT_POSITION_X };
	struct input_absinfo slot;
	int i;

	if (ioctl(in, EVIOCGMTSLOTS(sizeof(mt)), &mt) >= 0)
		for (i = 0; i < FINGERS; i++)
			finger[i].x = mt.value[i];
	mt.code = ABS_MT_POSITION_Y;
	if (ioctl(in, EVIOCGMTSLOTS(sizeof(mt)), &mt) >= 0)
		for (i = 0; i < FINGERS; i++)
			finger[i].y = mt.value[i];
	return ioctl(in, EVIOCGABS(ABS_MT_SLOT), &slot) < 0 ? 0 : slot.value;
}

int main(int argc, char **argv)
{
	int seconds = argc > 1 ? atoi(argv[1]) : 60;
	int touches = 0, lifted = 0, most = 0, reports = 0, lost = 0, beside = 0, slot;
	int lowx = 1 << 30, lowy = 1 << 30, highx = -1, highy = -1;
	struct input_absinfo ax, ay;
	struct input_event ev[64];
	struct sigaction sa = { .sa_handler = stop };
	int in, tty, i, j;
	double begin, last;

	setvbuf(stdout, NULL, _IOLBF, 0);
	in = open_touch();
	if (in < 0) {
		puts("STOP: no touchscreen; run \"ztouch on\" first");
		return 1;
	}
	fb = open("/dev/fb0", O_RDWR | O_CLOEXEC);
	if (fb < 0 || ioctl(fb, FBIOGET_VSCREENINFO, &var) || ioctl(fb, FBIOGET_FSCREENINFO, &fix)) {
		printf("STOP: no screen: %s\n", strerror(errno));
		return 1;
	}
	if (var.bits_per_pixel != 32 || var.xres > 4096 || ioctl(in, EVIOCGABS(ABS_MT_POSITION_X), &ax) ||
	    ioctl(in, EVIOCGABS(ABS_MT_POSITION_Y), &ay) || ax.maximum <= 0 || ay.maximum <= 0) {
		puts("STOP: this screen or touchscreen is not the expected kind");
		return 1;
	}
	printf("screen %ux%u, touch 0..%d x 0..%d\n", var.xres, var.yres, ax.maximum, ay.maximum);

	sigaction(SIGINT, &sa, NULL);
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGHUP, &sa, NULL);
	signal(SIGPIPE, SIG_IGN);	/* the text has to come back whatever happens to the shell */

	/* the kernel's text would otherwise be drawn over the picture */
	tty = open("/dev/tty0", O_RDWR | O_CLOEXEC);
	if (tty < 0 || ioctl(tty, KDSETMODE, KD_GRAPHICS))
		printf("the text stays on: %s\n", strerror(errno));

	box(0, 0, var.xres, var.yres, GREY);
	for (i = 0; i < 5; i++) {
		square[i].x = i == 4 ? ((int)var.xres - SIDE) / 2 : i & 1 ? (int)var.xres - SIDE - 60 : 60;
		square[i].y = i == 4 ? ((int)var.yres - SIDE) / 2 : i & 2 ? (int)var.yres - SIDE - 160 : 160;
		draw_square(i);
	}

	slot = first_state(in);
	begin = last = now();
	while (!stopped && now() - begin < seconds && !(hits == 5 && most > 1 && now() - last > 3)) {
		struct pollfd p = { .fd = in, .events = POLLIN };
		ssize_t got;

		if (poll(&p, 1, 200) <= 0)
			continue;
		got = read(in, ev, sizeof(ev));
		if (got < (ssize_t)sizeof(ev[0])) {
			if (got < 0 && (errno == EAGAIN || errno == EINTR))
				continue;
			puts("the touchscreen went away");
			break;
		}
		for (i = 0; i < (int)(got / sizeof(ev[0])); i++) {
			int down = 0;

			if (ev[i].type == EV_ABS && ev[i].code == ABS_MT_SLOT)
				slot = ev[i].value;
			if (slot < 0 || slot >= FINGERS)
				continue;
			if (ev[i].type == EV_ABS && ev[i].code == ABS_MT_TRACKING_ID) {
				finger[slot].down = finger[slot].new = ev[i].value >= 0;
				if (finger[slot].down)
					touches++;
				else
					lifted++;
			} else if (ev[i].type == EV_ABS && ev[i].code == ABS_MT_POSITION_X) {
				finger[slot].x = ev[i].value;
			} else if (ev[i].type == EV_ABS && ev[i].code == ABS_MT_POSITION_Y) {
				finger[slot].y = ev[i].value;
			}
			if (ev[i].type != EV_SYN)
				continue;
			if (ev[i].code == SYN_DROPPED)
				lost++;
			if (ev[i].code != SYN_REPORT)
				continue;
			reports++;
			last = now();
			for (j = 0; j < FINGERS; j++) {
				int x, y;

				if (!finger[j].down)
					continue;
				down++;
				lowx = finger[j].x < lowx ? finger[j].x : lowx;
				lowy = finger[j].y < lowy ? finger[j].y : lowy;
				highx = finger[j].x > highx ? finger[j].x : highx;
				highy = finger[j].y > highy ? finger[j].y : highy;
				x = finger[j].x * (int)var.xres / (ax.maximum + 1);
				y = finger[j].y * (int)var.yres / (ay.maximum + 1);
				if (!hit(x, y) && finger[j].new && hits < 5)
					beside++;
				finger[j].new = 0;
				box(x - DOT / 2, y - DOT / 2, DOT, DOT, trail[j % 5]);
			}
			most = down > most ? down : most;
		}
	}

	if (tty >= 0)
		ioctl(tty, KDSETMODE, KD_TEXT);	/* draws the text again */
	printf("%d touches, %d lifted, up to %d fingers together, %d reports, %d lost\n", touches, lifted, most, reports, lost);
	if (highx >= 0)
		printf("x %d..%d, y %d..%d\n", lowx, highx, lowy, highy);
	printf("squares:%s%s%s%s%s; %d touches beside the white one\n", hits > 0 ? " top-left" : "", hits > 1 ? " top-right" : "",
	       hits > 2 ? " bottom-left" : "", hits > 3 ? " bottom-right" : "", hits > 4 ? " middle" : "", beside);
	if (hits == 5 && most > 1 && touches == lifted) {
		puts("TOUCH_OK");
		return 0;
	}
	puts("TOUCH_INCOMPLETE");
	return 1;
}
