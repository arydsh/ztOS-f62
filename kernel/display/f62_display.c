// SPDX-License-Identifier: GPL-2.0
/*
 * The Galaxy F62's screen, taken over from the bootloader, with real page flips.
 *
 * S-Boot leaves the display running: one window of the display controller (DECON) shows
 * its framebuffer, by way of one DMA channel (IDMA) and the DSI link (DSIM), whenever the
 * panel asks for a picture, 60 times a second. simpledrm can only draw into that one
 * framebuffer. This driver also changes where the window reads from. So programs can draw
 * into one buffer while another is shown, and they are told when theirs has taken its
 * place. That is what smooth pictures need, and what lets the graphics chip draw straight
 * into them.
 *
 * It writes seven registers: address, line length and format of the picture, the request
 * to take them over, the trigger, and two of the link's to send the panel a command.
 * Sizes, clocks and supplies stay S-Boot's. If the display is not as S-Boot leaves it on
 * this phone, nothing is written and simpledrm stays.
 *
 * The panel has a memory of its own and shows what is in there. As Samsung's driver does,
 * a picture is only sent when there is a new one: the request is made, the trigger is
 * opened, the panel's next call takes the request over and starts the transfer, and the
 * trigger is closed. The function that shows a picture returns at that call, and then the
 * kernel tells the program that waits for it: from then on nobody reads the picture before.
 * Commands go to the panel when no transfer is under way.
 *
 * The panel gets three kinds of commands, all of them from Samsung's driver: display on and
 * off, the brightness (/sys/class/backlight/f62-panel, steps that look even, up to the 420
 * nits Samsung allows without the sun mode), and sleep, in which it needs next to nothing
 * and does not call. It goes to sleep half a second after it was switched off: when one
 * program gives the screen to another it is off for a moment too. It is woken as Samsung's
 * driver does it, with all its settings. If it does not call then, it is woken again, and
 * after three such failures it is not sent to sleep any more, only switched off.
 *
 * There is no way back to simpledrm but a restart, so it cannot be unloaded.
 *
 * Adapted from kernel/beyond1lte/decon/bx-decon.c of github.com/x13alx/ztOS-beyond1lte
 * (f7c94c8), which came from github.com/urinbayevoff/omonullos-beyondx (b05e159) and its
 * driver for the Galaxy S9+. Registers and the order of the steps are those of Samsung's
 * dpu20/cal_9820, the commands those of panel/s6e3fa9/s6e3fa9_m62_panel.h, both in
 * github.com/LineageOS/android_kernel_samsung_exynos9820 (a412cfa).
 */
#include <linux/aperture.h>
#include <linux/backlight.h>
#include <linux/delay.h>
#include <linux/dma-buf.h>
#include <linux/dma-mapping.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/workqueue.h>

#include <drm/clients/drm_client_setup.h>
#include <drm/drm_atomic_helper.h>
#include <drm/drm_drv.h>
#include <drm/drm_dumb_buffers.h>
#include <drm/drm_fb_dma_helper.h>
#include <drm/drm_fbdev_dma.h>
#include <drm/drm_fourcc.h>
#include <drm/drm_framebuffer.h>
#include <drm/drm_gem_dma_helper.h>
#include <drm/drm_gem_framebuffer_helper.h>
#include <drm/drm_managed.h>
#include <drm/drm_modes.h>
#include <drm/drm_prime.h>
#include <drm/drm_print.h>
#include <drm/drm_probe_helper.h>
#include <drm/drm_simple_kms_helper.h>

#ifndef RD	/* tests/display-chip.h puts a pretended display here */
#define RD(reg)		readl_relaxed(reg)
#define WR(v, reg)	writel_relaxed(v, reg)
#endif

#define WIDTH		1080
#define HEIGHT		2400
#define SBOOTS_PICTURE	0xca000000
#define PERIOD		16667			/* us between two calls of the panel */
#define SENDING		9500			/* us a picture is on its way */
#define LEVELS		511			/* the highest step of brightness */
#define FIRST_LEVEL	360			/* half the light, for when nobody says anything */

/* DECON_F, 0x19030000: cal_9820/regs-decon.h */
#define GLOBAL_CONTROL	0x0000
#define  IDLE		BIT(5)
#define TAKE_OVER	0x0060			/* bit n: what was written for window n */
#define TRIGGER		0x0070
#define  OPEN		BIT(0)
#define  CLOSED		BIT(4)
#define WINDOWS		0x0214			/* bit 4n: window n is on */
#define CHANNELS	0x0218			/* bits 4n to 4n+2: where it reads from */
#define WIN_START(n)	(0x1008 + 0x30 * (n))
#define WIN_END(n)	(0x100c + 0x30 * (n))
/* one of the DMA channels in 0x19070000: cal_9820/regs-dpp.h */
#define IN_CON		0x0008
#define  FORMAT		GENMASK(16, 11)
#define  FORMAT_XRGB	(4 << 11)		/* the top byte of a pixel means nothing */
#define SRC_SIZE	0x0010			/* the buffer's lines and pixels in a line */
#define IMG_SIZE	0x0018			/* what is shown of it */
#define ADDRESS		0x0040
/* DSIM0, 0x19080000: cal_9820/regs-dsim.h */
#define LANES		0x001c
#define  LANES_STOPPED	GENMASK(3, 0)
#define PACKET		0x0058
#define PAYLOAD		0x005c
#define FIFO		0x0068
#define  PACKETS_OUT	BIT(10)

#define SIZE(lines, pixels)	((lines) << 16 | (pixels))

static const u32 channel_at[] = { 0x1000, 0x6000, 0x2000, 0x5000, 0x3000, 0x4000 };

struct f62_display {
	struct drm_device drm;
	struct drm_simple_display_pipe pipe;
	struct drm_connector connector;
	void __iomem *decon, *idma, *dsim;
	u32 window;		/* its bit in TAKE_OVER */
	u32 src_size, in_con;	/* as they were last written */
	bool on;
	struct mutex link;	/* a picture or commands, not both; the next three as well */
	ktime_t taken;		/* when the panel last took a picture */
	bool asleep;		/* the panel */
	ktime_t slept;		/* when it was last sent to sleep or woken */
	struct delayed_work nap;
	struct backlight_device *light;
	void *black;
	dma_addr_t black_at;
};

/* How it goes, in /sys/module/f62_display/parameters/now */
static struct {
	u32 pictures, lost, unsent, foreign, sleeps, sleepless;
	u32 after[5];		/* so many calls after the one before: 1, 2, 3, more, after a pause */
} seen;

static int now_get(char *buf, const struct kernel_param *kp)
{
	return sysfs_emit(buf, "pictures=%u\nafter=%u %u %u %u\npauses=%u\nlost=%u\nunsent=%u\nforeign=%u\nsleeps=%u\nsleepless=%u\n",
			  seen.pictures, seen.after[0], seen.after[1], seen.after[2], seen.after[3], seen.after[4], seen.lost, seen.unsent,
			  seen.foreign, seen.sleeps, seen.sleepless);
}

static const struct kernel_param_ops now_ops = { .get = now_get };
module_param_cb(now, &now_ops, NULL, 0444);
MODULE_PARM_DESC(now, "pictures shown, how many calls of the panel after the one before, and what went wrong");

static bool commands = true;
module_param(commands, bool, 0644);
MODULE_PARM_DESC(commands, "0: never send the panel a command; switched off it shows black");

static bool sleep = true;
module_param(sleep, bool, 0644);
MODULE_PARM_DESC(sleep, "0: the panel is only switched off, it does not go to sleep");

static struct f62_display *of_pipe(struct drm_simple_display_pipe *pipe)
{
	return container_of(pipe, struct f62_display, pipe);
}

/* --- pictures --- */

static void trigger(struct f62_display *d, u32 how)
{
	WR((RD(d->decon + TRIGGER) & ~(OPEN | CLOSED)) | how, d->decon + TRIGGER);
}

/*
 * Open the trigger and wait until the panel has called and the window has taken over what
 * was requested. When the panel called shortly before, its next call is known to a few
 * hundred microseconds, and most of the time until then is slept through.
 */
static int wait_for_call(struct f62_display *d)
{
	s64 ago = ktime_us_delta(ktime_get(), d->taken);
	int since = ago % PERIOD;
	u32 v;

	trigger(d, OPEN);
	if (ago < 6 * PERIOD && since > 500 && since < PERIOD - 1200)
		usleep_range(PERIOD - 1000 - since, PERIOD - 800 - since);
	return read_poll_timeout(RD, v, !(v & d->window), 100, 50000, false, d->decon + TAKE_OVER);
}

static int show(struct f62_display *d, dma_addr_t at, u32 src_size)	/* under link */
{
	s64 gap;
	u32 v;

	/* the panel did not call in time for the one before, but it still may */
	if ((RD(d->decon + TAKE_OVER) & d->window) && wait_for_call(d))
		goto lost;

	v = (d->in_con & ~FORMAT) | FORMAT_XRGB;
	if (v != d->in_con)
		WR(v, d->idma + IN_CON);
	d->in_con = v;
	if (src_size != d->src_size)
		WR(src_size, d->idma + SRC_SIZE);
	d->src_size = src_size;
	wmb();	/* the picture itself is in memory */
	WR(lower_32_bits(at), d->idma + ADDRESS);
	RD(d->idma + ADDRESS);	/* it has arrived there: DECON is another device */

	WR(RD(d->decon + TAKE_OVER) | d->window, d->decon + TAKE_OVER);
	if (wait_for_call(d))
		goto lost;
	trigger(d, CLOSED);

	gap = ktime_us_delta(ktime_get(), d->taken);
	d->taken = ktime_get();
	seen.pictures++;
	seen.after[gap > 15 * PERIOD ? 4 : clamp_t(int, DIV_ROUND_CLOSEST((int)gap, PERIOD) - 1, 0, 3)]++;
	return 0;
lost:
	seen.lost++;
	drm_err_ratelimited(&d->drm, "the panel did not ask for a picture within 50 ms\n");
	return -ETIMEDOUT;
}

/* --- commands --- */

static int packet(struct f62_display *d, const u8 *b, unsigned int n)
{
	u32 v, id = n == 1 ? 0x05 : n == 2 ? 0x15 : 0x39, two = b[0] | (n > 1 ? b[1] << 8 : 0);
	unsigned int i;

	if (n > 2) {	/* a long one: its bytes first, then how many there are */
		for (i = 0; i < n; i += 4)
			WR(b[i] | (i + 1 < n ? b[i + 1] << 8 : 0) | (i + 2 < n ? b[i + 2] << 16 : 0) | (i + 3 < n ? (u32)b[i + 3] << 24 : 0),
			   d->dsim + PAYLOAD);
		two = n;
	}
	WR(two << 8 | id, d->dsim + PACKET);
	return read_poll_timeout(RD, v, v & PACKETS_OUT, 50, 20000, false, d->dsim + FIFO);
}

/* A command and what belongs to it, Samsung's with its bytes: s6e3fa9_m62_panel.h */
#define SEND(...)	{ sizeof((u8[]){ __VA_ARGS__ }), (const u8[]){ __VA_ARGS__ } }
struct bytes {
	u8 n;
	const u8 *b;
};

#define UNLOCK1		SEND(0x9f, 0xa5, 0xa5)
#define LOCK1		SEND(0x9f, 0x5a, 0x5a)
#define UNLOCK2		SEND(0xf0, 0x5a, 0x5a)
#define LOCK2		SEND(0xf0, 0xa5, 0xa5)
#define UNLOCK3		SEND(0xfc, 0x5a, 0x5a)
#define LOCK3		SEND(0xfc, 0xa5, 0xa5)

static const struct bytes display_on[] = { UNLOCK1, SEND(0x29), LOCK1 };
static const struct bytes display_off[] = { UNLOCK1, SEND(0x28), LOCK1 };
static const struct bytes sleep_in[] = { UNLOCK1, SEND(0x10), LOCK1 };
static const struct bytes sleep_out[] = { UNLOCK1, UNLOCK2, UNLOCK3, SEND(0x11) };
/* 10 ms after sleep_out: what Samsung's driver sets each time the screen comes on */
static const struct bytes settings[] = {
	SEND(0x2a, 0x00, 0x00, 0x04, 0x37),				/* columns 0 to 1079 */
	SEND(0x2b, 0x00, 0x00, 0x09, 0x5f),				/* lines 0 to 2399 */
	SEND(0x35, 0x00),						/* call for pictures */
	SEND(0xb9, 0x01, 0x80, 0xe8, 0x09, 0x00, 0x00, 0x00, 0x11, 0x03),	/* the touch screen's beat */
	SEND(0xc5, 0x0d, 0x10, 0x64, 0x1e, 0xaf, 0x05, 0x00, 0x26, 0xb0),	/* the link's clock */
	SEND(0xe5, 0x13), SEND(0xed, 0x00, 0x4c),			/* watch for faults */
	SEND(0xb4, 0x00, 0x55, 0x40, 0xff),
	SEND(0xb0, 0x51, 0xb8), SEND(0xb8, 0x02, 0x00),			/* less current: from byte 0x51 of b8 on */
	SEND(0xb0, 0x04, 0xb6), SEND(0xb6, 0x08),			/* smooth dimming */
	SEND(0x7a, 0x00),						/* no mask from its own memory, which is lost */
	SEND(0x53, 0x20), SEND(0x55, 0x00), SEND(0xb5, 0x19, 0x8d, 0x10),	/* no sun mode, all the light, 25 degrees */
};
static const struct bytes keys_away[] = { LOCK3, LOCK2, LOCK1 };
static const struct bytes before_light[] = { UNLOCK1, UNLOCK2, SEND(0x53, 0x20) }, after_light[] = { LOCK2, LOCK1 };

static int send(struct f62_display *d, const struct bytes *c, unsigned int n)
{
	unsigned int i;

	for (i = 0; i < n; i++)
		if (packet(d, c[i].b, c[i].n))
			return -ETIMEDOUT;
	return 0;
}
#define SEND_ALL(d, what)	send(d, what, ARRAY_SIZE(what))

/* No picture may be on its way: a command in the middle of one would be lost. */
static int quiet(struct f62_display *d)
{
	s64 left = SENDING - ktime_us_delta(ktime_get(), d->taken);
	u32 v;

	trigger(d, CLOSED);
	if (left > 0)
		usleep_range(left, left + 200);
	if (read_poll_timeout(RD, v, v & IDLE, 500, 40000, false, d->decon + GLOBAL_CONTROL) ||
	    read_poll_timeout(RD, v, (v & LANES_STOPPED) == LANES_STOPPED, 100, 20000, false, d->dsim + LANES))
		return -ETIMEDOUT;
	return 0;
}

static int unsent(struct f62_display *d, const char *what)
{
	seen.unsent++;
	drm_err_ratelimited(&d->drm, "the panel could not be told to %s (%08x %08x %08x)\n", what, RD(d->decon + GLOBAL_CONTROL),
			    RD(d->dsim + LANES), RD(d->dsim + FIFO));
	return -ETIMEDOUT;
}

/*
 * The panel's register is proportional to its light, 0x3ff are 420 nits. The steps look
 * even: they are of CIE L*, from 18.03 (10 nits; ztOS darkens the picture below that, as it
 * does on the Galaxy S9, whose lowest step this is) to 100.
 */
static unsigned int panel_value(unsigned int level)
{
	const u64 one = 1000000000000000ULL, l = 29336 + 70664 * min(level, LEVELS) / LEVELS;	/* (L* + 16) / 116, in 1/100000 */

	return div64_u64(l * l * l * 1023 + one / 2, one);
}

static int brightness(struct f62_display *d)
{
	unsigned int v = panel_value(d->light ? READ_ONCE(d->light->props.brightness) : FIRST_LEVEL);
	const u8 set[] = { 0x51, v >> 8, v }, take[] = { 0xf7, 0x03 };

	return packet(d, set, sizeof(set)) ?: packet(d, take, sizeof(take));
}

static int light_set(struct backlight_device *light)
{
	struct f62_display *d = bl_get_data(light);

	guard(mutex)(&d->link);
	if (!commands || d->asleep)	/* it is told when it wakes up */
		return 0;
	if (quiet(d) || SEND_ALL(d, before_light) || brightness(d) || SEND_ALL(d, after_light))
		return unsent(d, "change its brightness");
	return 0;
}

/* The kernel's text layer need not say when the screen goes off: pipe_disable knows. */
static bool light_follows(struct backlight_device *light, struct device *display)
{
	return false;
}

static const struct backlight_ops light_ops = { .update_status = light_set, .controls_device = light_follows };

static int switch_panel(struct f62_display *d, bool on)
{
	if (!commands)
		return 0;
	if (quiet(d) || (on ? SEND_ALL(d, display_on) : SEND_ALL(d, display_off)))
		return unsent(d, on ? "switch on" : "switch off");
	return 0;
}

static void fall_asleep(struct work_struct *work)
{
	struct f62_display *d = container_of(to_delayed_work(work), struct f62_display, nap);

	guard(mutex)(&d->link);
	if (d->on || d->asleep || !commands || !sleep)
		return;
	if (quiet(d) || SEND_ALL(d, sleep_in)) {
		unsent(d, "sleep");
		return;
	}
	d->slept = ktime_get();
	d->asleep = true;
	seen.sleeps++;
}

/* It can be woken 120 ms after it went to sleep, and has a picture to show 110 ms after that. */
static void wake(struct f62_display *d)
{
	s64 left = 120 - ktime_ms_delta(ktime_get(), d->slept);

	if (left > 0)
		msleep(left);
	d->slept = ktime_get();		/* for the next try, if there has to be one */
	if (quiet(d) || SEND_ALL(d, sleep_out)) {
		unsent(d, "wake up");
		return;
	}
	msleep(10);
	if (SEND_ALL(d, settings) || brightness(d) || SEND_ALL(d, keys_away))
		unsent(d, "take its settings");
	msleep(110);
}

/* If it never calls, it counts as asleep: the next picture is the next occasion to wake it. */
static void wake_with(struct f62_display *d, dma_addr_t at, u32 src_size)
{
	int tries;

	for (tries = 0; tries < 3; tries++) {
		wake(d);
		d->asleep = show(d, at, src_size);
		if (!d->asleep)
			return;
		if (++seen.sleepless == 3)
			sleep = false;
		drm_err_ratelimited(&d->drm, "the panel does not call after its sleep%s\n", sleep ? "" : ", it gets no more of that");
	}
}

/* --- what the kernel's graphics layer asks for, one thing at a time --- */

static void show_buffer(struct f62_display *d, struct drm_framebuffer *fb)
{
	dma_addr_t at = drm_fb_dma_get_gem_obj(fb, 0)->dma_addr;
	u32 src_size = SIZE(HEIGHT, fb->pitches[0] / 4);

	if (d->asleep)
		wake_with(d, at, src_size);
	else
		show(d, at, src_size);
}

static void pipe_enable(struct drm_simple_display_pipe *pipe, struct drm_crtc_state *crtc, struct drm_plane_state *plane)
{
	struct f62_display *d = of_pipe(pipe);

	guard(mutex)(&d->link);
	cancel_delayed_work(&d->nap);
	show_buffer(d, plane->fb);	/* first the picture, then the light */
	switch_panel(d, true);
	d->on = true;
}

/* The black picture is there so that nobody's buffer is read when its owner has it back. */
static void pipe_disable(struct drm_simple_display_pipe *pipe)
{
	struct f62_display *d = of_pipe(pipe);

	guard(mutex)(&d->link);
	d->on = false;
	show(d, d->black_at, SIZE(HEIGHT, WIDTH));
	if (!switch_panel(d, false))
		schedule_delayed_work(&d->nap, HZ / 2);
}

/* Also with the buffer that is shown already: the kernel's text comes that way. */
static void pipe_update(struct drm_simple_display_pipe *pipe, struct drm_plane_state *old)
{
	struct f62_display *d = of_pipe(pipe);

	guard(mutex)(&d->link);
	if (d->on && pipe->plane.state->fb)
		show_buffer(d, pipe->plane.state->fb);
}

static int pipe_check(struct drm_simple_display_pipe *pipe, struct drm_plane_state *plane, struct drm_crtc_state *crtc)
{
	struct drm_framebuffer *fb = plane->fb;

	return !fb || (fb->width == WIDTH && fb->height == HEIGHT && !fb->offsets[0] && !(fb->pitches[0] % 4) &&
		       fb->pitches[0] / 4 <= 65534) ? 0 : -EINVAL;
}

static const struct drm_simple_display_pipe_funcs pipe_funcs = {
	.check = pipe_check,
	.enable = pipe_enable,
	.disable = pipe_disable,
	.update = pipe_update,
};

static int get_modes(struct drm_connector *connector)
{
	static const struct drm_display_mode mode = { DRM_MODE_INIT(60, WIDTH, HEIGHT, 70, 155) };

	return drm_connector_helper_get_modes_fixed(connector, &mode);
}

static const struct drm_connector_helper_funcs connector_helpers = {
	.get_modes = get_modes,
};

static const struct drm_connector_funcs connector_funcs = {
	.reset = drm_atomic_helper_connector_reset,
	.fill_modes = drm_helper_probe_single_connector_modes,
	.destroy = drm_connector_cleanup,
	.atomic_duplicate_state = drm_atomic_helper_connector_duplicate_state,
	.atomic_destroy_state = drm_atomic_helper_connector_destroy_state,
};

static const struct drm_mode_config_funcs mode_funcs = {
	.fb_create = drm_gem_fb_create_with_dirty,
	.atomic_check = drm_atomic_helper_check,
	.atomic_commit = drm_atomic_helper_commit,
};

/* The graphics chip needs lines that are a multiple of 64 bytes. 1080 pixels are not. */
static int dumb_create(struct drm_file *file, struct drm_device *drm, struct drm_mode_create_dumb *args)
{
	int ret = drm_mode_size_dumb(drm, args, 64, 0);

	return ret ? ret : drm_gem_dma_dumb_create_internal(file, drm, args);
}

/*
 * What the window shows has to lie in one piece below 4 GB, like the buffers made here.
 * Mesa offers those of the graphics chip as well, and is prepared for a no.
 */
static struct drm_gem_object *import(struct drm_device *drm, struct dma_buf *buf)
{
	if (drm_gem_is_prime_exported_dma_buf(drm, buf))
		return drm_gem_prime_import(drm, buf);
	seen.foreign++;
	return ERR_PTR(-EINVAL);
}

DEFINE_DRM_GEM_DMA_FOPS(fops);

static const struct drm_driver driver = {
	.driver_features = DRIVER_GEM | DRIVER_MODESET | DRIVER_ATOMIC,
	DRM_GEM_DMA_DRIVER_OPS_WITH_DUMB_CREATE(dumb_create),
	.gem_prime_import = import,
	.fbdev_probe = drm_fbdev_dma_driver_fbdev_probe,
	.fops = &fops,
	.name = "exynos",	/* older Mesas pair only names they know with a Mali */
	.desc = "Galaxy F62 screen",
	.major = 1,
};

/* --- taking over --- */

/*
 * Only DECON is read at first, and then the one channel that is in use: a part that is
 * switched off does not answer, and that would stop the phone.
 */
static int find_window(struct f62_display *d, struct device *dev, void __iomem *channels)
{
	u32 on = RD(d->decon + WINDOWS), from = RD(d->decon + CHANNELS), n, channel;

	n = on & 0x111111 ? __ffs(on & 0x111111) / 4 : 0;
	channel = from >> 4 * n & 7;
	if ((on & 0x111111) != 1 << 4 * n || channel >= ARRAY_SIZE(channel_at) || RD(d->decon + WIN_START(n)) ||
	    RD(d->decon + WIN_END(n)) != SIZE(HEIGHT - 1, WIDTH - 1))
		return dev_err_probe(dev, -ENODEV, "not one window over the whole screen: %08x %08x %08x %08x\n", on, from,
				     RD(d->decon + WIN_START(n)), RD(d->decon + WIN_END(n)));
	d->window = BIT(n);
	d->idma = channels + channel_at[channel];
	d->src_size = RD(d->idma + SRC_SIZE);
	d->in_con = RD(d->idma + IN_CON);
	dev_info(dev, "window %u, channel %u: %08x, %08x of %08x, %08x, trigger %08x, link %08x %08x\n", n, channel, RD(d->idma + ADDRESS),
		 RD(d->idma + IMG_SIZE), d->src_size, d->in_con, RD(d->decon + TRIGGER), RD(d->dsim + LANES), RD(d->dsim + FIFO));
	if (RD(d->idma + ADDRESS) != SBOOTS_PICTURE || RD(d->idma + IMG_SIZE) != SIZE(HEIGHT, WIDTH) || d->src_size != SIZE(HEIGHT, WIDTH) ||
	    (d->in_con & FORMAT & ~FORMAT_XRGB))
		return dev_err_probe(dev, -ENODEV, "it does not show S-Boot's framebuffer\n");
	return 0;
}

static int f62_display_probe(struct platform_device *pdev)
{
	static const u32 formats[] = { DRM_FORMAT_XRGB8888 };
	static const struct backlight_properties light = {
		.type = BACKLIGHT_RAW, .max_brightness = LEVELS, .brightness = FIRST_LEVEL, .scale = BACKLIGHT_SCALE_NON_LINEAR,
	};
	struct backlight_device *light_device;
	struct device *dev = &pdev->dev;
	void __iomem *channels;
	struct drm_device *drm;
	struct f62_display *d;
	int ret;

	d = devm_drm_dev_alloc(dev, &driver, struct f62_display, drm);
	if (IS_ERR(d))
		return PTR_ERR(d);
	drm = &d->drm;
	d->decon = devm_platform_ioremap_resource(pdev, 0);
	channels = devm_platform_ioremap_resource(pdev, 1);
	d->dsim = devm_platform_ioremap_resource(pdev, 2);
	if (IS_ERR(d->decon) || IS_ERR(channels) || IS_ERR(d->dsim))
		return dev_err_probe(dev, -ENODEV, "its registers are taken\n");
	mutex_init(&d->link);
	INIT_DELAYED_WORK(&d->nap, fall_asleep);
	ret = find_window(d, dev, channels);
	if (ret)
		return ret;

	/* all that can fail comes before simpledrm is sent away */
	d->black = dmam_alloc_attrs(dev, WIDTH * HEIGHT * 4, &d->black_at, GFP_KERNEL, DMA_ATTR_WRITE_COMBINE);
	if (!d->black)
		return -ENOMEM;
	memset(d->black, 0, WIDTH * HEIGHT * 4);
	ret = drmm_mode_config_init(drm);
	if (ret)
		return ret;
	drm->mode_config.min_width = drm->mode_config.max_width = WIDTH;
	drm->mode_config.min_height = drm->mode_config.max_height = HEIGHT;
	drm->mode_config.preferred_depth = 24;
	drm->mode_config.funcs = &mode_funcs;
	ret = drm_connector_init(drm, &d->connector, &connector_funcs, DRM_MODE_CONNECTOR_DSI);
	if (ret)
		return ret;
	drm_connector_helper_add(&d->connector, &connector_helpers);
	ret = drm_simple_display_pipe_init(drm, &d->pipe, &pipe_funcs, formats, ARRAY_SIZE(formats), NULL, &d->connector);
	if (ret)
		return ret;
	drm_mode_config_reset(drm);

	ret = aperture_remove_conflicting_devices(SBOOTS_PICTURE, WIDTH * HEIGHT * 4, driver.name);
	if (ret)
		return ret;
	ret = drm_dev_register(drm, 0);
	if (ret)
		return ret;
	__module_get(THIS_MODULE);
	drm_client_setup_with_fourcc(drm, formats[0]);

	light_device = devm_backlight_device_register(dev, "f62-panel", dev, d, &light_ops, &light);
	if (IS_ERR(light_device))
		dev_err(dev, "no control of the brightness (%ld)\n", PTR_ERR(light_device));
	else
		d->light = light_device;
	return 0;
}

static const struct of_device_id f62_display_match[] = {
	{ .compatible = "ztos,f62-display" },
	{ },
};
MODULE_DEVICE_TABLE(of, f62_display_match);

static struct platform_driver f62_display_driver = {
	.probe = f62_display_probe,
	.driver = {
		.name = "f62-display",
		.of_match_table = f62_display_match,
		.suppress_bind_attrs = true,
	},
};
module_platform_driver(f62_display_driver);

MODULE_DESCRIPTION("Galaxy F62 screen, as S-Boot leaves it");
MODULE_LICENSE("GPL");
