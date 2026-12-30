// SPDX-License-Identifier: GPL-2.0
/*
 * Shows pictures as a program does that wants them smooth: it draws into one buffer while
 * another is on the screen, and goes on when the kernel says that the new one was taken.
 * It needs no library, so that it runs among the startup files as well. For run-emulator.py
 * --graphics, and for the phone (on-phone-graphics.sh).
 *
 *   page-test <action>...	one after the other:
 *	flip=<n>	n pictures, as fast as the screen takes them
 *	slow=<n>	the same, but each needs 20 ms to be drawn
 *	picture		one with known colours in known places
 *	same=<n>	say n times that the picture on the screen was changed
 *	off, on		the screen
 *	sleep=<ms>
 *	wrong		ask for what the driver has to refuse
 *
 *	cc -static -O2 -Wall -Wextra -o page-test page-test.c
 */
#include <drm/drm.h>
#include <drm/drm_fourcc.h>
#include <drm/drm_mode.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/dma-heap.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define BUFFERS 3

static struct buffer {
	uint32_t handle, fb, pitch, *at;
	int bar;		/* where its bar is */
} buffers[BUFFERS];
static struct drm_mode_modeinfo mode;
static uint32_t crtc, connector, dpms;
static int fd = -1, shown;

static int ask(unsigned long what, void *arg)
{
	int r;

	do
		r = ioctl(fd, what, arg);
	while (r && (errno == EINTR || errno == EAGAIN));
	return r;
}

static void must(int failed, const char *what)
{
	if (failed) {
		printf("STOP: %s: %s\n", what, strerror(errno));
		exit(1);
	}
}

static int64_t now_us(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000000LL + t.tv_nsec / 1000;
}

static void open_screen(void)
{
	uint32_t crtcs[8], connectors[8], encoders[8], props[64];
	uint64_t values[64];
	struct drm_mode_modeinfo modes[8];
	struct drm_mode_card_res res = { 0 };
	struct drm_mode_get_connector c = { 0 };
	char name[32];

	for (int i = 0; i < 4; i++) {	/* the graphics chip is a card as well, but without a screen */
		snprintf(name, sizeof(name), "/dev/dri/card%d", i);
		fd = open(name, O_RDWR | O_CLOEXEC);
		if (fd < 0)
			continue;
		memset(&res, 0, sizeof(res));
		res.crtc_id_ptr = (uintptr_t)crtcs;
		res.connector_id_ptr = (uintptr_t)connectors;
		res.encoder_id_ptr = (uintptr_t)encoders;
		res.count_crtcs = res.count_connectors = res.count_encoders = 8;
		if (!ask(DRM_IOCTL_MODE_GETRESOURCES, &res) && res.count_connectors && res.count_crtcs)
			break;
		close(fd);
		fd = -1;
	}
	must(fd < 0, "no screen");
	crtc = crtcs[0];
	connector = c.connector_id = connectors[0];
	c.modes_ptr = (uintptr_t)modes;
	c.props_ptr = (uintptr_t)props;
	c.prop_values_ptr = (uintptr_t)values;
	c.encoders_ptr = (uintptr_t)encoders;
	c.count_modes = c.count_encoders = 8;
	c.count_props = 64;
	must(ask(DRM_IOCTL_MODE_GETCONNECTOR, &c) || !c.count_modes, "the screen has no mode");
	mode = modes[0];
	for (uint32_t i = 0; i < c.count_props && i < 64; i++) {
		struct drm_mode_get_property p = { .prop_id = props[i] };

		if (!ask(DRM_IOCTL_MODE_GETPROPERTY, &p) && !strcmp(p.name, "DPMS"))
			dpms = props[i];
	}
}

static int frame(uint32_t w, uint32_t h, uint32_t format, uint32_t handle, uint32_t pitch, uint32_t offset, uint32_t *id)
{
	struct drm_mode_fb_cmd2 f = { .width = w, .height = h, .pixel_format = format, .handles = { handle }, .pitches = { pitch }, .offsets = { offset } };
	int r = ask(DRM_IOCTL_MODE_ADDFB2, &f);

	*id = f.fb_id;
	return r;
}

static void bar(struct buffer *b, int y, uint32_t colour)
{
	for (int i = 0; i < 100; i++)
		for (int x = 0; x < mode.hdisplay; x++)
			b->at[(y + i) * (b->pitch / 4) + x] = colour;
}

static void make_buffers(void)
{
	for (struct buffer *b = buffers; b < buffers + BUFFERS; b++) {
		struct drm_mode_create_dumb d = { .width = mode.hdisplay, .height = mode.vdisplay, .bpp = 32 };
		struct drm_mode_map_dumb m = { 0 };

		must(ask(DRM_IOCTL_MODE_CREATE_DUMB, &d), "no buffer");
		m.handle = b->handle = d.handle;
		b->pitch = d.pitch;
		must(ask(DRM_IOCTL_MODE_MAP_DUMB, &m), "the buffer cannot be mapped");
		b->at = mmap(NULL, d.size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
		must(b->at == MAP_FAILED, "the buffer cannot be mapped");
		must(frame(d.width, d.height, DRM_FORMAT_XRGB8888, d.handle, d.pitch, 0, &b->fb), "the buffer cannot be shown");
		for (size_t i = 0; i < d.size / 4; i++)
			b->at[i] = 0x202020;
		bar(b, b->bar = 0, 0xffffff);
	}
}

static void show(void)		/* the first picture sets the mode */
{
	struct drm_mode_crtc c = { .crtc_id = crtc, .fb_id = buffers[shown].fb, .set_connectors_ptr = (uintptr_t)&connector,
				   .count_connectors = 1, .mode = mode, .mode_valid = 1 };

	must(ask(DRM_IOCTL_MODE_SETCRTC, &c), "the picture cannot be shown");
}

static int64_t flip(int to)	/* when it was taken, or 0 */
{
	struct drm_mode_crtc_page_flip f = { .crtc_id = crtc, .fb_id = buffers[to].fb, .flags = DRM_MODE_PAGE_FLIP_EVENT };
	struct drm_event_vblank e;
	struct pollfd p = { .fd = fd, .events = POLLIN };

	must(ask(DRM_IOCTL_MODE_PAGE_FLIP, &f), "no flip");
	if (poll(&p, 1, 2000) != 1 || read(fd, &e, sizeof(e)) != sizeof(e) || e.base.type != DRM_EVENT_FLIP_COMPLETE)
		return 0;
	shown = to;
	return e.tv_sec * 1000000LL + e.tv_usec;
}

static int smaller(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }

static void flips(int n, int draw_us)
{
	int *gaps = calloc(n, sizeof(*gaps)), late = 0;
	int64_t begin = 0, last = 0;

	must(!gaps, "no memory");
	for (int i = 0; i <= n; i++) {
		int to = (shown + 1) % BUFFERS, y = i * 12 % (mode.vdisplay - 100);
		struct buffer *b = &buffers[to];
		int64_t t = now_us(), taken;

		bar(b, b->bar, 0x202020);
		bar(b, b->bar = y, i & 1 ? 0xffffff : 0xffff00);
		while (draw_us && now_us() - t < draw_us)
			;
		taken = flip(to);
		if (!taken) {
			printf("STOP: nobody said that picture %d was taken\n", i);
			exit(1);
		}
		if (i) {
			gaps[i - 1] = taken - last;
			late += taken - last > 25000;
		} else {
			begin = taken;
		}
		last = taken;
	}
	qsort(gaps, n, sizeof(*gaps), smaller);
	printf("%d pictures in %d ms, that is %.1f a second; between two of them %.1f to %.1f ms, 98 %% at most %.1f; %d late\n", n,
	       (int)((last - begin) / 1000), n * 1e6 / (last - begin), gaps[0] / 1e3, gaps[n - 1] / 1e3, gaps[(n - 1) * 98 / 100] / 1e3, late);
	free(gaps);
}

/* a different colour in each corner, and one line down each edge */
static void picture(void)
{
	static const uint32_t corner[] = { 0xff0000, 0x00ff00, 0x0000ff, 0xffff00 };
	int to = (shown + 1) % BUFFERS, w = mode.hdisplay, h = mode.vdisplay;
	struct buffer *b = &buffers[to];

	for (int y = 0; y < h; y++)
		for (int x = 0; x < w; x++)
			b->at[y * (b->pitch / 4) + x] = !x || x == w - 1 ? 0xffffff :
							(x < 200 || x >= w - 200) && (y < 200 || y >= h - 200) ? corner[(y >= 200) * 2 + (x >= 200)] : 0x404040;
	b->bar = 0;
	printf("picture %s\n", flip(to) ? "shown" : "not taken");
}

static int screen(int on)
{
	struct drm_mode_connector_set_property p = { .value = on ? 0 : 3, .prop_id = dpms, .connector_id = connector };

	return ask(DRM_IOCTL_MODE_SETPROPERTY, &p);
}

static void wrong(void)
{
	struct buffer *b = &buffers[(shown + 1) % BUFFERS];
	struct drm_mode_crtc_page_flip f = { .crtc_id = crtc };
	struct drm_mode_create_dumb big = { .width = 1088, .height = 2500, .bpp = 32 };
	struct dma_heap_allocation_data heap = { .len = 1088 * 4 * 2400, .fd_flags = O_RDWR | O_CLOEXEC };
	struct drm_prime_handle prime = { 0 };
	uint32_t id;
	int from, refused = 0;

	/* sizes and formats that are not the screen's */
	refused += frame(540, 1200, DRM_FORMAT_XRGB8888, b->handle, b->pitch, 0, &id) != 0;
	refused += frame(1080, 2400, DRM_FORMAT_RGB565, b->handle, b->pitch, 0, &id) != 0;
	refused += frame(1080, 2400, DRM_FORMAT_XRGB8888, b->handle, 1080 * 4 - 64, 0, &id) != 0;
	/* a picture that does not begin where its buffer does */
	if (!ask(DRM_IOCTL_MODE_CREATE_DUMB, &big) && !frame(1080, 2400, DRM_FORMAT_XRGB8888, big.handle, big.pitch, big.pitch, &id)) {
		f.fb_id = id;
		refused += ask(DRM_IOCTL_MODE_PAGE_FLIP, &f) != 0;
	}
	/* memory of others, in many pieces */
	from = open("/dev/dma_heap/system", O_RDWR | O_CLOEXEC);
	if (from >= 0 && !ioctl(from, DMA_HEAP_IOCTL_ALLOC, &heap)) {
		prime.fd = heap.fd;
		refused += ask(DRM_IOCTL_PRIME_FD_TO_HANDLE, &prime) != 0;
	}
	printf("refused %d of 5\n", refused);
}

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	open_screen();
	make_buffers();
	show();
	printf("%dx%d at %d, %d bytes a line\n", mode.hdisplay, mode.vdisplay, mode.vrefresh, buffers[0].pitch);
	for (int i = 1; i < argc; i++) {
		char *v = strchr(argv[i], '=');
		int n = v ? atoi(v + 1) : 0;

		if (!strncmp(argv[i], "flip=", 5) && n > 1) {
			flips(n, 0);
		} else if (!strncmp(argv[i], "slow=", 5) && n > 1) {
			flips(n, 20000);
		} else if (!strcmp(argv[i], "picture")) {
			picture();
		} else if (!strncmp(argv[i], "same=", 5)) {
			struct drm_mode_fb_dirty_cmd d = { .fb_id = buffers[shown].fb };
			int64_t t = now_us();

			for (int k = 0; k < n; k++)
				must(ask(DRM_IOCTL_MODE_DIRTYFB, &d), "same");
			printf("%d times the same in %d ms\n", n, (int)((now_us() - t) / 1000));
		} else if (!strcmp(argv[i], "off") || !strcmp(argv[i], "on")) {
			printf("%s: %d\n", argv[i], screen(argv[i][1] == 'n'));
		} else if (!strncmp(argv[i], "sleep=", 6)) {
			usleep(n * 1000);
		} else if (!strcmp(argv[i], "wrong")) {
			wrong();
		} else {
			printf("STOP: what is %s?\n", argv[i]);
			return 2;
		}
	}
	return 0;
}
