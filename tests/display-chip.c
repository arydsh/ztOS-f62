// SPDX-License-Identifier: GPL-2.0
/*
 * A stand-in for the F62's display controller, the link to the panel and the panel, for
 * run-emulator.py --graphics and test-system.py. It is compiled into f62_display.ko, whose
 * source is the real one but for display-chip.h.
 *
 * It does what the registers say, as far as Samsung's driver shows what that is: the panel
 * calls every 16.7 ms; if the trigger is open then, the window takes over what was
 * requested, and one picture is on its way for 9 ms. Asleep the panel does not call, and
 * after that it wants every setting it gets from Samsung's driver, in the same order and
 * with the same pauses.
 *
 * It judges as well, in /sys/module/f62_display/parameters:
 *   bad     accesses nobody should make: other registers, other bits, pictures that are not
 *           in memory, changes while a request waits, commands the panel would not get
 *   drawn   pictures that were changed while they were the one shown. For the kernel's text
 *           that is normal, a program that flips must not do it
 *   writes  how many there were
 *   is      window's address, size and format as taken over, pictures sent, panel on or off
 *   panel   awake or asleep, its brightness (the register), how often it changed
 *
 * and the world around it:
 *   setup   when loading: 0 as S-Boot leaves it, 1 to 6 something else
 *   calls   0: the panel never calls
 *   period  between two calls, in us
 *   deaf    1: the link takes no commands
 *   mute    so many times, being woken, the panel does not call
 *   verbose 1: every write goes to the kernel's log
 */
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/memblock.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/spinlock.h>
#include "display-chip.h"
#undef devm_platform_ioremap_resource

#define SENDING		9000	/* us */
#define TAKING		150	/* us for a command */
#define SBOOTS_PICTURE	0xca000000

enum { DECON, DMA, DSIM };
static u32 regs[3][0x10000 / 4];
static const struct { u32 at, size; } blocks[] = { { 0x19030000, 0x10000 }, { 0x19070000, 0x7000 }, { 0x19080000, 0x100 } };

static DEFINE_SPINLOCK(lock);
static ktime_t called, taken, told;	/* the panel's last call, picture and command */
static ktime_t slept, woken;
static u32 shown[3];			/* address, size, format */
static u32 mark, sent;
static bool panel_on = true, asleep, silent;
static int keys, step, light = -1, lit = -1, lights;	/* which are open; how many settings it has; brightness */
static u8 bytes[16];
static int nbytes;
static int setup, calls = 1, period = 16667, deaf, mute, bad, drawn, writes, verbose;

/* Samsung's m62_init_cmdtbl from the command after 11 on, without what sets the brightness. A
 * b0 is how its driver sends one that does not begin with the first byte of a register. 7a is
 * from s6e3fa9_aod_panel.h. */
static const char *const settings[] = { "2a00000437", "2b0000095f", "3500", "b90180e8090000001103", "c50d10641eaf050026b0", "e513", "ed004c",
					"b4005540ff", "b051b8", "b80200", "b004b6", "b608", "7a00", "5320", "5500", "b5198d10" };
#define SET_UP	((int)ARRAY_SIZE(settings))

module_param(setup, int, 0444);
module_param(calls, int, 0644);
module_param(period, int, 0644);
module_param(deaf, int, 0644);
module_param(mute, int, 0644);
module_param(bad, int, 0644);
module_param(drawn, int, 0644);
module_param(writes, int, 0644);
module_param(verbose, int, 0644);

static void wrong(const char *what, u32 at, u32 v)
{
	if (++bad <= 20)
		pr_info("display-chip: BAD: %s: %08x %08x\n", what, at, v);
}

static bool in_memory(u32 at, u32 size)
{
	return pfn_is_map_memory(PHYS_PFN(at)) && pfn_is_map_memory(PHYS_PFN(at + (size >> 16) * (size & 0xffff) * 4 - 1));
}

/* a few hundred of its pixels, all over it */
static u32 look(void)
{
	u32 sum = 0, i;

	if (shown[0] != SBOOTS_PICTURE && in_memory(shown[0], shown[1]))
		for (i = 0; i < 700; i++)
			sum = sum * 31 + READ_ONCE(((u32 *)phys_to_virt(shown[0]))[i * 3701]);
	return sum;
}

static s64 since(ktime_t t) { return ktime_us_delta(ktime_get(), t); }
static bool sending(void) { return since(taken) < SENDING; }

/* what has happened since somebody last looked */
static void advance(void)
{
	s64 n = div_s64(since(called), period);
	u32 *trigger = &regs[DECON][0x70 / 4], *request = &regs[DECON][0x60 / 4], *dma = &regs[DMA][0x1000 / 4];

	if (n <= 0)
		return;
	called = ktime_add_us(called, n * period);
	if (!calls || silent || asleep || step < SET_UP || (*trigger & 0x11) != 1)
		return;
	taken = called;
	sent += n;
	if (*request & 0x20) {
		if (look() != mark)
			drawn++;
		shown[0] = dma[0x40 / 4];
		shown[1] = dma[0x10 / 4];
		shown[2] = dma[0x08 / 4];
		*request &= ~0x20;
		mark = look();
	}
}

void __iomem *chip_map(struct platform_device *pdev, unsigned int n)
{
	struct resource *r = platform_get_resource(pdev, IORESOURCE_MEM, n);
	u32 *decon = regs[DECON], *dma = &regs[DMA][0x1000 / 4];

	if (!r || r->start != blocks[n].at || resource_size(r) != blocks[n].size) {
		wrong("the device tree puts it elsewhere", n, r ? r->start : 0);
		return IOMEM_ERR_PTR(-EINVAL);
	}
	if (n == DECON) {
		called = taken = ktime_get();
		step = SET_UP;		/* S-Boot has done that */
		decon[0x70 / 4] = 0x1281;	/* uniLoader's */
		decon[0x214 / 4] = setup == 1 ? 0 : setup == 2 ? 0x110000 : 0x100000;
		decon[0x218 / 4] = setup == 3 ? 0x700000 : 0;
		decon[(0x1008 + 5 * 0x30) / 4] = 0;
		decon[(0x100c + 5 * 0x30) / 4] = setup == 4 ? 0x0bdf059f : 0x095f0437;
		dma[0x40 / 4] = setup == 5 ? 0xc0000000 : SBOOTS_PICTURE;
		dma[0x10 / 4] = dma[0x18 / 4] = 0x09600438;
		dma[0x08 / 4] = setup == 6 ? 0x02004000 : 0x02000000;
		shown[0] = dma[0x40 / 4];
		shown[1] = dma[0x10 / 4];
		shown[2] = dma[0x08 / 4];
	}
	return (void __iomem *)regs[n];
}

static int where(const void __iomem *reg, u32 *at)
{
	int n;

	for (n = 0; n < 3; n++) {
		*at = (const char __force *)reg - (char *)regs[n];
		if (*at < blocks[n].size)
			return n;
	}
	wrong("no register", 0, 0);
	return -1;
}

u32 chip_read(const void __iomem *reg)
{
	unsigned long flags;
	u32 at, v;
	int n = where(reg, &at);

	if (n < 0)
		return 0;
	spin_lock_irqsave(&lock, flags);
	advance();
	v = regs[n][at / 4];
	switch (blocks[n].at + at) {
	case 0x19030000:
		v = sending() ? 0x10 : 0x20;
		break;
	case 0x19030060:
	case 0x19030070:
	case 0x19030214:
	case 0x19030218:
	case 0x19031000 ... 0x19031120:
	case 0x19071008:
	case 0x19071010:
	case 0x19071018:
	case 0x19071040:
		break;
	case 0x1908001c:
		v = sending() ? 0x400 : 0x10f;
		break;
	case 0x19080068:
		v = deaf || since(told) < TAKING ? 0x10000 : 0x500;
		break;
	default:
		wrong("read, but it may not answer", blocks[n].at + at, 0);
	}
	spin_unlock_irqrestore(&lock, flags);
	return v;
}

/* what the panel does with a command, and what it needs for that */
static void obey(const u8 *b, int n)
{
	static const char *const open[] = { "9fa5a5", "f05a5a", "fc5a5a" }, *const shut[] = { "9f5a5a", "f0a5a5", "fca5a5" };
	char c[40];
	int i;

	snprintf(c, sizeof(c), "%*phN", n, b);
#define IS(what) !strcmp(c, what)
	for (i = 0; i < 3; i++)
		if (IS(open[i]) || IS(shut[i])) {
			keys = IS(open[i]) ? keys | 1 << i : keys & ~(1 << i);
			return;
		}
	if (IS("11") && keys == 7 && since(slept) >= 120000 && since(woken) >= 120000) {
		asleep = false;
		silent = mute > 0;
		mute -= silent;
		step = 0;
		woken = ktime_get();
	} else if (asleep) {
		wrong("it is asleep, or was not for long enough", b[0], n);
	} else if (step < SET_UP) {
		if (!IS(settings[step]) || keys != 7 || since(woken) < 10000)
			wrong("not the setting that comes next, or too soon", b[0], step);
		step++;
	} else if ((IS("28") || IS("29")) && keys & 1) {
		if (since(woken) < 120000)
			wrong("too soon after its sleep", b[0], n);
		panel_on = IS("29");
	} else if (IS("10") && keys & 1 && !panel_on) {
		asleep = true;
		step = 0;
		lit = -1;
		slept = ktime_get();
	} else if (IS("5320") && (keys & 3) == 3) {
	} else if (n == 3 && b[0] == 0x51 && b[1] < 4 && (keys & 3) == 3) {
		light = b[1] << 8 | b[2];
	} else if (IS("f703") && (keys & 3) == 3 && light >= 0) {
		lit = light;
		lights++;
	} else {
		wrong("not a command for this panel, or without its key", b[0], n);
	}
}

/* the link: the command's bytes are in the register, or before it in the other one */
static void command(u32 v)
{
	u32 id = v & 0xff, n = id == 0x05 ? 1 : id == 0x15 ? 2 : id == 0x39 ? v >> 8 & 0xffff : 0;
	u8 two[] = { v >> 8, v >> 16 };

	if (sending())
		wrong("a command while a picture is on its way", v, 0);
	else if (since(told) < TAKING)
		wrong("a command on top of another", v, 0);
	else if (n < 1 || n > sizeof(bytes) || (n > 2 ? id != 0x39 || nbytes != round_up(n, 4) : id == 0x39 || nbytes || v >> (8 + 8 * n)))
		wrong("not how a command is sent", v, nbytes);
	else
		obey(n > 2 ? bytes : two, n);
	nbytes = 0;
	told = ktime_get();
}

void chip_write(u32 v, void __iomem *reg)
{
	unsigned long flags;
	u32 at, was;
	int n = where(reg, &at);

	if (n < 0)
		return;
	spin_lock_irqsave(&lock, flags);
	advance();
	was = regs[n][at / 4];
	writes++;
	if (verbose)
		pr_info("display-chip: %08x = %08x\n", blocks[n].at + at, v);
	if (n == DMA && regs[DECON][0x60 / 4] & 0x20)
		wrong("changed while a request waits", blocks[n].at + at, v);
	switch (blocks[n].at + at) {
	case 0x19030060:
		if ((was ^ v) & ~0x20 || !(v & 0x20))
			wrong("other windows", at, v);
		if (look() != mark)
			drawn++;
		mark = look();
		break;
	case 0x19030070:
		if ((was ^ v) & ~0x11 || (v & 0x11) == 0x11 || !(v & 0x11))
			wrong("the trigger", at, v);
		break;
	case 0x19071008:
		if (v != 0x02002000)
			wrong("the format", at, v);
		break;
	case 0x19071010:
		if (v >> 16 != 2400 || ((v & 0xffff) != 1080 && ((v & 0xffff) < 1080 || (v & 0xffff) % 16)))
			wrong("the size", at, v);
		break;
	case 0x19071040:
		if (v & 0xfff || !in_memory(v, regs[DMA][0x1010 / 4]))
			wrong("not a picture in memory", at, v);
		break;
	case 0x19080058:
		command(v);
		break;
	case 0x1908005c:
		if (nbytes < sizeof(bytes))
			memcpy(bytes + nbytes, &v, 4);
		nbytes += 4;
		break;
	default:
		wrong("written", blocks[n].at + at, v);
	}
	regs[n][at / 4] = v;
	spin_unlock_irqrestore(&lock, flags);
}

static int is_get(char *buf, const struct kernel_param *kp)
{
	unsigned long flags;
	int n;

	spin_lock_irqsave(&lock, flags);
	advance();
	n = sysfs_emit(buf, "%08x %08x %08x %u %s\n", shown[0], shown[1], shown[2], sent, panel_on ? "on" : "off");
	spin_unlock_irqrestore(&lock, flags);
	return n;
}

static const struct kernel_param_ops is_ops = { .get = is_get };
module_param_cb(is, &is_ops, NULL, 0444);

static int panel_get(char *buf, const struct kernel_param *kp)
{
	return sysfs_emit(buf, "%s %d %d\n", asleep ? "asleep" : step < SET_UP ? "without settings" : "awake", lit, lights);
}

static const struct kernel_param_ops panel_ops = { .get = panel_get };
module_param_cb(panel, &panel_ops, NULL, 0444);
