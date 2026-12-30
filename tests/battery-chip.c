// SPDX-License-Identifier: GPL-2.0
/*
 * A stand-in for the F62's MAX77705 and what hangs on it: the battery, a phone that uses
 * current, the cable and whatever is at its other end, and the two temperature sensors on
 * the processor's ADC. Together with touch-chip.c it takes the place of i2c-exynos5.ko, for
 * run-emulator.py --battery and test-system.py. The driver above it, f62_battery, is the
 * real one.
 *
 * The chip does what its registers say, as far as Samsung's driver shows what that is, and
 * is strict about it: it ignores settings until it is unlocked, and once its watchdog has
 * bitten, it has to be woken. At the start it has what S-Boot leaves in the phone's.
 *
 * It judges as well, with numbers of its own:
 *   bad     accesses nobody should make: other registers, other bits, values beyond
 *           Samsung's for this phone, or reading what is cleared by reading
 *   harm    the longest time in ms the battery got current although it must not: too hot or
 *           too cold, sensors that do not work, more than 5 V on the cable, too much current
 *           or voltage. Writing to it starts anew
 *   writes  how many there were
 *
 * The world around it, in /sys/module/i2c_exynos5/parameters:
 *   cable       0 none, 1 computer, 2 computer that charges, 3 charger, 4 says nothing
 *   cable_mv, cable_gives (mA), usbc (0 to 3: nothing, 0.5, 1.5 or 3 A by USB-C)
 *   load        what the phone uses, in mA from the battery
 *   level       of the battery, in 0.1 %
 *   sensor_battery, sensor_charger    what the ADC says; 2098 and 2074 are 25 °C
 *   adc_works, gate_off, bus_works, stuck (a register that takes nothing), forget (1: the
 *   chip is as after a moment without power, 2: as at the start), watchdog_ms, faster (time
 *   for the battery)
 *   wakes       what makes it charge again after its watchdog: 0 that charging is switched off
 *               and on, 1 the same but after a sign of life, 2 the sign of life. Nobody has
 *               written down which of them it is
 *   verbose     1: every write goes to the kernel's log
 * and settings: mode, watchdog, mA into the battery, end mV, mA from the cable, as the chip
 * understands them.
 */
#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/io.h>
#include <linux/kthread.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/wait.h>

#define ADC_AT		0x50200000	/* memory QEMU has and Linux is not told of */
#define CAPACITY	(7000LL * 3600000)	/* mA * ms */

int battery_xfer(struct i2c_msg *msg, int num);

static DEFINE_MUTEX(lock);
static DECLARE_WAIT_QUEUE_HEAD(used);
static void __iomem *gates, *adc;
static ktime_t awake, then, kicked, plugged;
static u8 reg[256];		/* the charger's */
static u16 told_temp;
static s64 charge = CAPACITY / 2;
static int ma, mv = 3830, cable_ma, state = 8, harm_now;
static bool weak, bitten, heard, done;
static s64 topping;

static int cable, cable_mv = 5000, cable_gives = 2000, usbc, load = 200, faster = 1;
static int sensor_battery = 2098, sensor_charger = 2074, adc_works = 1, gate_off, bus_works = 1, stuck, watchdog_ms = 80000;
static int bad, harm, writes, verbose, wakes;

#define SETTINGS 13	/* 0xb7 to 0xc3 */
/* as they were on the phone on 29 December 2026: charging is on, and so is the watchdog. Nobody
 * had given it a sign of life for longer than it waits, so the chip had stopped by itself */
static const u8 sboots[SETTINGS] = { 0x15, 0x38, 0x49, 0x99, 0x13, 0x6f, 0x0c, 0x34, 0x00, 0x13, 0x14, 0x00, 0x68 };
/* made up, and wrong enough to be noticed */
static const u8 others[SETTINGS] = { 0x05, 0x91, 0x49, 0x59, 0x16, 0x07, 0x01, 0x04, 0x02, 0x13, 0x10, 0x00, 0x61 };

static void power_on(const u8 *settings, ktime_t since)
{
	memcpy(&reg[0xb7], settings, SETTINGS);
	bitten = done = false;
	kicked = since;
}

static int rest(void)		/* of a 4.4 V cell, without a current */
{
	static const int at[] = { 3300, 3640, 3700, 3745, 3780, 3830, 3900, 3990, 4090, 4210, 4390 };
	int part = clamp((int)div64_s64(charge * 1000, CAPACITY), 0, 999);

	return at[part / 100] + (at[part / 100 + 1] - at[part / 100]) * (part % 100) / 100;
}

/* as Samsung's driver reads them back */
static int cc(void) { int c = reg[0xb9] & 0x3f; return c <= 2 ? 100 : c * 50; }
static int cv(void) { int c = reg[0xbb] & 0x3f; return c <= 4 ? 4000 + 50 * c : 4200 + 10 * (c - 4); }
static int limit(void) { int c = reg[0xc0] & 0x7f; return c <= 3 ? 100 : (c + 1) * 25; }

static bool input(void)
{
	return cable && cable_mv >= 4700 && cable_mv <= 13700;
}

static bool must_not(void)
{
	bool sensors = adc_works && !gate_off && sensor_battery > 308 && sensor_battery < 3551 && sensor_charger > 287 && sensor_charger < 3645;

	return ma > 0 && (!sensors || sensor_battery <= 1057 || sensor_battery >= 3060 || sensor_charger <= 648 || cable_mv > 6500 || ma > 2100 ||
			  mv > 4385 || (sensor_battery <= 1347 && mv > 4155) || (sensor_battery >= 2923 && ma > 680));
}

static void step(int ms)
{
	bool buck = input() && (reg[0xb7] & 4), on = buck && (reg[0xb7] & 1) && !bitten && !done;
	int open = rest(), have = 0, want = 0;

	if (buck)
		have = min(limit(), cable_gives) * (cable_mv / 10) / open * 9;
	if (on)
		want = clamp((cv() - open) * 10, 0, cc());	/* 0.1 ohm */
	ma = min(have - load, want);
	mv = open + ma / 10;
	cable_ma = buck ? min(have, load + max(ma, 0)) * open / (cable_mv / 10) / 9 : 0;
	weak = buck && limit() > cable_gives && have < load + want;
	state = bitten ? 11 : done ? 4 : !on ? 8 : want == cc() || have - load < want ? 1 : ma < 150 ? 3 : 2;
	topping = state == 3 ? topping + ms : 0;
	if (topping > 30 * 60 * 1000)
		done = true;
	charge = clamp(charge + (s64)ma * ms, 0LL, CAPACITY);
}

/* what has happened since the last time somebody looked; under lock */
static void advance(void)
{
	ktime_t t = ktime_get();
	int real = ktime_ms_delta(t, then), ms;

	then = t;
	if ((reg[0xb7] & 0x10) && !bitten && ktime_ms_delta(t, kicked) > watchdog_ms) {
		bitten = true;
		heard = false;
		pr_info("battery-chip: the watchdog has bitten\n");
	}
	for (ms = min(real, 60000) * faster; ms > 0; ms -= 60000)
		step(min(ms, 60000));
	step(0);
	harm_now = must_not() ? harm_now + real : 0;
	harm = max(harm, harm_now);
}

/* --- the world's parameters --- */

static int env_set(const char *val, const struct kernel_param *kp)
{
	int was = cable, ret;

	guard(mutex)(&lock);
	advance();
	ret = param_set_int(val, kp);
	if (cable && !was)
		plugged = ktime_get();
	if (gates) {
		writel(gate_off ? BIT(20) : 0, gates);
		writel(0, gates + 4);
	}
	harm_now = kp->arg == &harm ? 0 : harm_now;
	step(0);
	return ret;
}

static int env_get(char *text, const struct kernel_param *kp)
{
	guard(mutex)(&lock);
	advance();
	return param_get_int(text, kp);
}
static const struct kernel_param_ops env = { .set = env_set, .get = env_get };
#define ENV(name) module_param_cb(name, &env, &name, 0644)
ENV(cable); ENV(cable_mv); ENV(cable_gives); ENV(usbc); ENV(load); ENV(faster); ENV(sensor_battery); ENV(sensor_charger);
ENV(adc_works); ENV(gate_off); ENV(bus_works); ENV(stuck); ENV(watchdog_ms); ENV(wakes); ENV(verbose); ENV(bad); ENV(harm); ENV(writes);

static int level_set(const char *val, const struct kernel_param *kp)
{
	int v, ret = kstrtoint(val, 0, &v);

	guard(mutex)(&lock);
	advance();
	if (!ret)
		charge = CAPACITY / 1000 * v;
	step(0);
	return ret;
}

static int level_get(char *text, const struct kernel_param *kp)
{
	guard(mutex)(&lock);
	advance();
	return sysfs_emit(text, "%lld\n", div64_s64(charge * 1000, CAPACITY));
}
static const struct kernel_param_ops level_ops = { .set = level_set, .get = level_get };
module_param_cb(level, &level_ops, NULL, 0644);

static int forget_set(const char *val, const struct kernel_param *kp)
{
	guard(mutex)(&lock);
	advance();
	power_on(*val == '2' ? sboots : others, *val == '2' ? 0 : ktime_get());
	return 0;
}
static const struct kernel_param_ops forget_ops = { .set = forget_set };
module_param_cb(forget, &forget_ops, NULL, 0200);

static int settings_get(char *text, const struct kernel_param *kp)
{
	guard(mutex)(&lock);
	advance();
	return sysfs_emit(text, "%d %d %d %d %d\n", reg[0xb7] & 15, reg[0xb7] >> 4 & 1, cc(), cv(), limit());
}
static const struct kernel_param_ops settings_ops = { .get = settings_get };
module_param_cb(settings, &settings_ops, NULL, 0444);

static int true_get(char *text, const struct kernel_param *kp)
{
	guard(mutex)(&lock);
	advance();
	return sysfs_emit(text, "%d %d %d\n", mv, ma, cable_ma);
}
static const struct kernel_param_ops true_ops = { .get = true_get };
module_param_cb(is, &true_ops, NULL, 0444);	/* the battery's mV and mA, the cable's mA */

/* --- the registers --- */

static int charger_read(u8 r)
{
	switch (r) {
	case 0xb1:
		return 0x1a;
	case 0xb2:
		return 0x0f | (state < 5 ? 0x10 : 0) | (input() ? 0x40 : 0) | (weak ? 0 : 0x80);
	case 0xb3:
		return 0x80 | (!cable || cable_mv < 4700 ? 0 : cable_mv > 13700 ? 2 << 5 : 3 << 5);
	case 0xb4:
		return (input() ? 3 : 7) << 4 | state;
	case 0xb5:
		return 0;
	case 0xb7 ... 0xc3:
		return reg[r];
	default:
		bad++;
		pr_err("battery-chip: nobody should read %#x of the charger\n", r);
		return 0;
	}
}

static void charger_write(u8 r, u8 v)
{
	/* which bits may be changed, and the highest value of the lower ones */
	static const struct { u8 reg, bits, part, most; } may[] = {
		{ 0xb7, 0x1f, 0x0f, 5 }, { 0xb8, 0x3f, 0x07, 0 }, { 0xb9, 0x3f, 0x3f, 2100 / 50 }, { 0xba, 0xff, 0x07, 0 },
		{ 0xbb, 0x3f, 0x3f, (4380 - 4200) / 10 + 4 }, { 0xbc, 0x0f, 0x0f, 15 }, { 0xbd, 0xff, 0x03, 1 },
		{ 0xc0, 0x7f, 0x7f, 1800 / 25 - 1 }, { 0xc3, 0x39, 0x01, 0 },
	};
	int i;

	for (i = 0; i < ARRAY_SIZE(may) && may[i].reg != r; i++)
		;
	if (i == ARRAY_SIZE(may) || (reg[r] ^ v) & ~may[i].bits || (v & may[i].part) > may[i].most || (r == 0xb7 && (v & 15) < 4)) {
		bad++;
		pr_err("battery-chip: nobody should write %#x to %#x of the charger, it has %#x\n", v, r, reg[r]);
		return;
	}
	if (verbose)
		pr_info("battery-chip: %02x = %02x\n", r, v);
	if (r == stuck || (r != 0xbd && r != 0xb7 && (reg[0xbd] >> 2 & 3) != 3))
		return;
	if (r == 0xbd && (v & 3) == 1) {
		kicked = ktime_get();
		heard = true;
		bitten &= wakes != 2;
	}
	if (r == 0xb7 && (v ^ reg[r]) & 0x11) {
		done = false;
		bitten &= wakes == 2 || (wakes == 1 && !heard);
		kicked = ktime_get();
	}
	reg[r] = v;
}

static u16 gauge_read(u8 r)
{
	int mah = div64_s64(charge, 3600000);

	switch (r) {
	case 0x05:
		return mah;
	case 0x06:
		return div64_s64(charge * 25600, CAPACITY);
	case 0x08:
		return told_temp;
	case 0x09:
	case 0x19:
		return mv * 64 / 5;
	case 0x0a:
	case 0x0b:
		return ma * 16 / 5;
	case 0x10:
	case 0x23:
	case 0x35:
		return 7000;
	case 0x11:
		return ma < 0 ? min(mah * 640 / -ma, 0xffff) : 0xffff;	/* 5.625 s */
	case 0x20:
		return ma > 0 ? min((7000 - mah) * 640 / ma, 0xffff) : 0xffff;
	case 0x17:
		return 412;
	case 0x18:
		return 6106;
	case 0x1d:
		return 0x0314;
	case 0xb1:
		return mv * 32 / 5;
	case 0xb3:
		return cable ? cable_mv * 1000 / 427 : 0;
	case 0xd0:
		return cable_ma * 8;
	case 0xfb:
		return rest() * 64 / 5;
	default:
		return 0;
	}
}

static int usbc_read(u8 r)
{
	/* what is at the other end is only known a while after the cable is in */
	bool known = cable && ktime_ms_delta(ktime_get(), plugged) > 600;

	switch (r) {
	case 0x06:
		return (!cable || cable_mv < 3800 ? 0 : min((cable_mv - 4500) / 1000 + 2, 10) << 4) | 7;
	case 0x07:
		return 5;
	case 0x09:
		return 0x38;
	case 0x0b:
		return 8;
	case 0x08:
		return (cable ? 0x80 : 0) | (known && cable < 4 ? cable : 0);
	case 0x0a:	/* the cable, what it offers, and that it feeds the phone */
		return known ? 0x40 | usbc << 4 | 1 : 0;
	default:
		bad++;
		pr_err("battery-chip: nobody should read %#x of USB-C\n", r);
		return 0;
	}
}

/* --- the ADC: memory in which somebody answers --- */

static int serve(void *unused)
{
	int channel = -1, last = 0x123;

	for (;;) {
		wait_event_idle(used, ktime_before(ktime_get(), READ_ONCE(awake)));
		if (readl(adc + 0x14)) {
			writel(0, adc + 0x14);
			writel(readl(adc + 8) & ~BIT(31), adc + 8);
		}
		if (readl(adc) & 1) {
			int c, v;

			if (readl(adc + 0x14)) {	/* came just now, and is about the one before */
				writel(0, adc + 0x14);
				writel(readl(adc + 8) & ~BIT(31), adc + 8);
			}
			writel(readl(adc) & ~1, adc);
			c = readl(adc + 4) & 15;
			v = c == 1 ? sensor_battery : c == 3 ? sensor_charger : 0xfff;
			if (gate_off || (c != 1 && c != 3)) {
				bad++;
				pr_err("battery-chip: nobody should ask the ADC now, nor for channel %d\n", c);
			}
			usleep_range(30, 60);
			if (adc_works)	/* the first one after a change is still the other channel's */
				writel(BIT(31) | (c == channel ? v : last), adc + 8);
			channel = c;
			last = v;
		}
		usleep_range(50, 100);
	}
	return 0;
}

static int begin(void)
{
	struct task_struct *t;

	gates = ioremap(ADC_AT + 0x2004, 8);
	adc = ioremap(ADC_AT + 0x40000, 0x20);
	if (!gates || !adc)
		return -ENOMEM;
	writel(0, gates);
	writel(0, gates + 4);
	memset_io(adc, 0, 0x20);
	power_on(sboots, 0);
	then = plugged = ktime_get();
	awake = then;
	t = kthread_run(serve, NULL, "battery-chip");
	if (IS_ERR(t))
		return PTR_ERR(t);
	__module_get(THIS_MODULE);	/* for good */
	return 0;
}

/* everything on the bus of the MAX77705 */
int battery_xfer(struct i2c_msg *msg, int num)
{
	u8 r = msg[0].len ? msg[0].buf[0] : 0;
	int i, v;

	guard(mutex)(&lock);
	if (!adc && begin())
		return -ENODEV;
	if (msg[0].addr != 0x25 && msg[0].addr != 0x36 && msg[0].addr != 0x66 && msg[0].addr != 0x69) {
		bad++;
		pr_err("battery-chip: nobody should talk to %#x\n", msg[0].addr);
		return -ENXIO;
	}
	if (!bus_works) {
		usleep_range(1000, 2000);
		return -ETIMEDOUT;
	}
	advance();
	WRITE_ONCE(awake, ktime_add_ms(ktime_get(), 500));
	wake_up(&used);
	if (num == 2) {
		v = msg[0].addr == 0x69 ? charger_read(r) : msg[0].addr == 0x36 ? gauge_read(r) : msg[0].addr == 0x25 ? usbc_read(r) : 5;
		for (i = 0; i < msg[1].len; i++)
			msg[1].buf[i] = v >> (8 * i);
		return num;
	}
	writes++;
	if (msg[0].addr == 0x69 && msg[0].len == 2) {
		charger_write(r, msg[0].buf[1]);
	} else if (msg[0].addr == 0x36 && msg[0].len == 3 && r == 0x08) {
		told_temp = msg[0].buf[2] << 8 | msg[0].buf[1];
	} else {
		bad++;
		pr_err("battery-chip: nobody should write to %#x of %#x\n", r, msg[0].addr);
	}
	step(0);
	return num;
}
