// SPDX-License-Identifier: GPL-2.0-only
/*
 * f62_battery: the battery of the Galaxy F62 (chip MAX77705: charger, gauge and USB-C).
 *
 * It tells ztOS how the battery is, under the names ztOS knows from the Galaxy S9, and with
 * charge=1 it charges it as well, and switches the phone off before the battery is damaged.
 * Without charge=1 nothing is written to the chip: the driver only says what it would do.
 *
 * When to charge, and how fast, is in f62-charge-rules.h. The registers, and what Samsung
 * writes to them on this phone, are from max77705_charger.c and max77705_fuelgauge.c of
 * LineageOS (android_kernel_samsung_exynos9820, a412cfa). That a few of these writes are
 * enough, and how the temperature sensors are read, comes from the Galaxy S10 port, by
 * x13alx with Claude (github.com/x13alx/ztOS-beyond1lte, f7c94c8).
 *
 * If this driver fails, or Linux does:
 *   - the chip has a watchdog. It gets its sign of life only after a look at which all could
 *     be read and each setting was found in the chip. Without it the chip stops charging by
 *     itself after a while;
 *   - a setting that is not there after it was written ends the charging;
 *   - unloaded, before a restart and before switching off it stops charging and lets the
 *     phone take 400 mA, which is how Samsung's kernel leaves the chip to the boot loader.
 *
 * The fast charger next to it (PCA9468) is never touched, nor anything above 5 V used.
 *
 * The chip is left out of the device tree, so that no other driver can take hold of it.
 * i2c-exynos5.ko has to be loaded before this one.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/delay.h>
#include <linux/i2c.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/power_supply.h>
#include <linux/reboot.h>
#include <linux/timekeeping.h>
#include <linux/workqueue.h>

#include "f62-charge-rules.h"

static bool charge;
module_param(charge, bool, 0444);
MODULE_PARM_DESC(charge, "1: charge the battery, and switch the phone off when it is empty (0: only look)");
static int end_mv = 4270;
module_param(end_mv, int, 0444);
MODULE_PARM_DESC(end_mv, "charge up to this voltage, 4000 to 4380 mV");
static int most_in = 1500;
module_param(most_in, int, 0444);
MODULE_PARM_DESC(most_in, "take no more than this from the cable, 100 to 1800 mA");
static int most_ma = 1500;
module_param(most_ma, int, 0444);
MODULE_PARM_DESC(most_ma, "put no more than this into the battery, 100 to 2100 mA");
static int every_ms = 10000;
module_param(every_ms, int, 0444);
MODULE_PARM_DESC(every_ms, "look at everything this often, 100 to 20000 ms");
static unsigned long cmgp = 0x15c00000;
module_param(cmgp, ulong, 0400);
MODULE_PARM_DESC(cmgp, "where the block with the ADC is; another place only for tests on the PC");

static DEFINE_MUTEX(lock);	/* for all below */
static struct f62_rules rules;
static struct {
	struct f62_seen s;
	int input, details;	/* the charger's DTLS_00 and DTLS_01 */
	int mv, ma;		/* right now; s has the averages */
	unsigned long at;	/* jiffies of these two */
	int cable_mv, cable_ma;	/* measured */
	int charge, full, design, cycles, rested_mv, to_empty, to_full;	/* the gauge's words */
	time64_t second;
	bool refuses;		/* the chip did not take a setting */
	bool ends;		/* the phone was told to switch itself off */
	unsigned int looks, failures;
} now;
static unsigned long next_look;
static int soon;		/* this many of the next looks do not wait */

/* --- the chip --- */

#define BUS		0x15d60000	/* the I2C controller */
#define USBC		0x25
#define GAUGE		0x36
#define CHARGER		0x69

/* charger. 0xb0 is cleared by reading it, and not needed */
#define INT_OK		0xb2
#define DTLS_00		0xb3
#define DTLS_01		0xb4
#define CNFG_00		0xb7
#define CNFG_01		0xb8
#define CNFG_02		0xb9
#define CNFG_03		0xba
#define CNFG_04		0xbb
#define CNFG_05		0xbc
#define CNFG_06		0xbd
#define CNFG_09		0xc0
#define CNFG_12		0xc3
/* USB-C. 0x02 to 0x05 are cleared by reading them, and not needed */
#define USBC_STATUS1	0x06
#define BC_STATUS	0x08
#define CC_STATUS0	0x0a
/* gauge */
#define G_STATUS	0x00
#define G_CHARGE	0x05
#define G_LEVEL		0x06
#define G_TEMP		0x08
#define G_MV		0x09
#define G_MA		0x0a
#define G_AVERAGE_MA	0x0b
#define G_TO_EMPTY	0x11
#define G_CYCLES	0x17
#define G_DESIGN	0x18
#define G_AVERAGE_MV	0x19
#define G_CONFIG	0x1d
#define G_TO_FULL	0x20
#define G_FULL		0x35
#define G_CABLE_MV	0xb3
#define G_CABLE_MA	0xd0
#define G_RESTED_MV	0xfb

#define MODE_OFF	0x04	/* the phone is fed by the cable, the battery gets nothing */
#define MODE_ON		0x05
#define WATCHDOG	0x10

static struct i2c_adapter *bus;
static struct i2c_client *owned[2];
static bool dead;		/* something did not answer: the rest of this look can be spared */

static int transfer(u8 chip, char way, u8 reg, int size, union i2c_smbus_data *d)
{
	int ret, tries;

	if (dead)
		return -EIO;
	for (tries = 0; tries < 3; tries++) {
		ret = i2c_smbus_xfer(bus, chip, 0, way, reg, size, d);
		if (!ret)
			return 0;
	}
	dead = true;
	return ret;
}

static int get(u8 chip, u8 reg)
{
	union i2c_smbus_data d;

	return transfer(chip, I2C_SMBUS_READ, reg, I2C_SMBUS_BYTE_DATA, &d) ?: d.byte;
}

static int set(u8 reg, u8 value)
{
	union i2c_smbus_data d = { .byte = value };

	return transfer(CHARGER, I2C_SMBUS_WRITE, reg, I2C_SMBUS_BYTE_DATA, &d);
}

static int word(u8 reg)		/* of the gauge */
{
	union i2c_smbus_data d;

	return transfer(GAUGE, I2C_SMBUS_READ, reg, I2C_SMBUS_WORD_DATA, &d) ?: d.word;
}

/* some bits of a charger register: written if they are others, and read back */
static int put(u8 reg, u8 mask, u8 bits)
{
	int v = get(CHARGER, reg);

	if (v < 0 || (v & mask) == bits)
		return min(v, 0);
	v = set(reg, (v & ~mask) | bits) ?: get(CHARGER, reg);
	if (v < 0 || (v & mask) == bits)
		return min(v, 0);
	pr_err_ratelimited("register %#04x does not take %#04x, it stays %#04x\n", reg, bits, v);
	return -EIO;
}

/* --- the temperature sensors, on the processor's own ADC --- */

#define GATES		0x2004	/* its clock's two gates */
#define ADC		0x40000
#define ADC_CON1	0x00
#define ADC_CON2	0x04
#define ADC_DAT		0x08
#define ADC_INT_ST	0x14
#define ADC_DONE	BIT(31)

static void __iomem *gates, *adc;

/* Its registers must not be read without a clock: that would hang the phone. */
static bool adc_runs(void)
{
	int i;

	for (i = 0; i < 2; i++)
		if ((readl(gates + 4 * i) & (BIT(20) | BIT(21))) == BIT(20))
			return false;
	return true;
}

static int convert(unsigned int channel)
{
	u32 v;
	int ret;

	writel((readl(adc + ADC_CON2) & ~15) | channel, adc + ADC_CON2);
	writel(readl(adc + ADC_CON1) | 1, adc + ADC_CON1);
	if (readl(adc + ADC_DAT) & ADC_DONE)	/* that is still about the one before */
		msleep(20);
	ret = readl_poll_timeout(adc + ADC_DAT, v, v & ADC_DONE, 200, 100000);
	writel(1, adc + ADC_INT_ST);
	if (ret) {	/* set up as by Samsung's kernel it will work the next time, if it can */
		writel(4, adc + ADC_CON1);
		writel(2, adc + ADC_CON1);
		writel(0x60, adc + ADC_CON2);
	}
	return ret ?: v & 0xfff;
}

/* the mean of three out of five, without the highest and the lowest */
static bool sensor(unsigned int channel, const short *points, int *t)
{
	int i, v, sum = 0, low = INT_MAX, high = 0;

	for (i = 0; i < 5; i++) {
		v = convert(channel);
		if (v < 0)
			return false;
		sum += v;
		low = min(low, v);
		high = max(high, v);
	}
	return f62_temperature(points, (sum - low - high) / 3, t);
}

/* --- a look --- */

/* What the other end says it gives, in mA: by its data lines (BC 1.2) or by USB-C. */
static int offered(void)
{
	static const int bc[] = { 0, F62_IN_USB, 1500, 1800 };	/* nothing, computer, computer that charges, charger */
	static const int usbc[] = { 0, 500, 1500, 3000 };
	static const int maker[] = { 0, 1800, F62_IN_USB, 1000, 1800, 1800, 1800, 0 };	/* Samsung 2 A, Apple 0.5 1 2 2.4 A, 3 A */
	int a = get(USBC, BC_STATUS), b = get(USBC, CC_STATUS0);

	if (a < 0 || b < 0) {
		dead = false;		/* it charges without knowing this, only slower */
		return F62_IN_USB;
	}
	return max3(max(bc[a & 3], F62_IN_USB), maker[a >> 3 & 7], usbc[b >> 4 & 3]);
}

static int to_mv(int w)
{
	return w * 5 / 64;	/* 78.125 uV */
}

static int to_ma(int w)
{
	return (s16)w * 5 / 16;	/* 312.5 uA, with 5 mOhm */
}

static bool gauge(struct f62_seen *s)
{
	int status = word(G_STATUS), mv = word(G_MV), ma = word(G_MA);

	s->mv = to_mv(word(G_AVERAGE_MV));
	s->ma = to_ma(word(G_AVERAGE_MA));
	s->level = word(G_LEVEL) * 10 / 256;
	now.charge = word(G_CHARGE);
	now.full = word(G_FULL);
	now.design = word(G_DESIGN);
	now.cycles = word(G_CYCLES);
	now.rested_mv = to_mv(word(G_RESTED_MV));
	now.to_empty = word(G_TO_EMPTY);
	now.to_full = word(G_TO_FULL);
	now.cable_mv = word(G_CABLE_MV) * 427 / 1000;
	now.cable_ma = word(G_CABLE_MA) / 8;
	if (dead)
		return false;
	now.mv = to_mv(mv);
	now.ma = to_ma(ma);
	now.at = jiffies;
	/* bit 3: no battery. And no voltage a battery cannot have, nor one far from its average */
	return !(status & BIT(3)) && s->mv >= 2500 && s->mv <= 4700 && abs(s->mv - now.mv) <= 500;
}

/* The chip's part of charging says it has stopped, although nobody told it to. */
static bool stopped_itself(void)
{
	int state = now.details & 15;

	return state == 6 || state == 8 || state == 11;	/* a timer, off, the watchdog */
}

/* What was decided, into the chip. Every setting is looked at each time: it may have lost them. */
static int apply(void)
{
	bool on = rules.why == F62_CHARGES;
	const struct { u8 reg, mask, bits; } want[] = {
		/* neither stops after some hours nor starts again by itself */
		{ CNFG_01, 0x3f, 0x38 },
		{ CNFG_02, 0x3f, rules.ma / 50 },
		/* its own end: 150 mA, and half an hour more; stays connected below 2.6 V */
		{ CNFG_03, 0xff, 0x98 },
		{ CNFG_04, 0x3f, rules.mv <= 4200 ? (rules.mv - 4000) / 50 : (rules.mv - 4200) / 10 + 4 },
		/* no more than 6.2 A out of the battery */
		{ CNFG_05, 0x0f, 0x0f },
		{ CNFG_09, 0x7f, rules.in_ma / 25 - 1 },
		/* takes only what the cable gives without falling below 4.6 V */
		{ CNFG_12, 0x39, now.s.cable ? 0x28 : 0x20 },
	};
	int ret, i;

	ret = put(CNFG_06, 0xfc, 0xec);		/* unlocked, and it takes less from a weak cable */
	if (!ret && (!on || stopped_itself()))
		ret = put(CNFG_00, 0x0f | WATCHDOG, MODE_OFF | WATCHDOG);
	for (i = 0; !ret && i < ARRAY_SIZE(want); i++)
		ret = put(want[i].reg, want[i].mask, want[i].bits);
	if (!ret && on)
		ret = put(CNFG_00, 0x0f | WATCHDOG, MODE_ON | WATCHDOG);
	if (!ret)	/* the sign of life. These two bits are not a setting: they say nothing when read */
		ret = set(CNFG_06, 0xec | 1);
	if (ret) {
		dead = false;
		put(CNFG_00, 0x0f, MODE_OFF);
	}
	return ret;
}

/* the gauge judges the level by the temperature, and has no sensor: it is told, if it is set up for that */
static void tell_gauge(int t)
{
	union i2c_smbus_data d = { .word = t * 256 / 10 };
	int config = word(G_CONFIG);

	if (config >= 0 && config & BIT(8))
		transfer(GAUGE, I2C_SMBUS_WRITE, G_TEMP, I2C_SMBUS_WORD_DATA, &d);
}

static const char *const reasons[] = {
	[F62_CHARGES] = "charging",
	[F62_NO_CABLE] = "no cable",
	[F62_BLIND] = "not charging: the battery or its temperature cannot be read",
	[F62_NOT_5V] = "not charging: more than 5 V on the cable",
	[F62_IS_HOT] = "not charging: too hot",
	[F62_IS_COLD] = "not charging: too cold",
	[F62_NEVER_FULL] = "not charging: more went in than the battery can hold. Plug the cable in anew to try again",
	[F62_FULL] = "not charging: full",
};

static const char *reason(void)
{
	if (now.refuses)
		return "not charging: the charger does not do what it is told";
	if (rules.why == F62_FULL && rules.warm)
		return "not charging: too warm for more than it has";
	return reasons[rules.why];
}

static void say(const struct f62_rules *before, const char *said)
{
	const struct f62_seen *s = &now.s;
	const char *text = reason();

	if (text == said && (text != reasons[F62_CHARGES] ||
	    (rules.in_ma == before->in_ma && rules.ma == before->ma && rules.mv == before->mv)))
		return;
	if (text == reasons[F62_CHARGES])
		pr_info("%scharging, up to %d mA from the cable, %d mA into the battery, %d mV\n",
			charge ? "" : "would be ", rules.in_ma, rules.ma, rules.mv);
	else
		pr_info("%s\n", text);
	if (s->gauge && s->warmth)
		pr_info("the battery has %d.%d %%, %d mV, %d mA and %d C, the charger %d C\n", s->level / 10, s->level % 10, s->mv, s->ma,
			DIV_ROUND_CLOSEST(s->battery, 10), DIV_ROUND_CLOSEST(s->charger, 10));
}

static int percent(void)
{
	return clamp((now.s.level + 5) / 10, 0, 100);
}

static int status(void)
{
	if (!now.s.cable)
		return POWER_SUPPLY_STATUS_DISCHARGING;
	if (charge && rules.why == F62_FULL && !rules.warm)
		return POWER_SUPPLY_STATUS_FULL;
	return now.s.ma > 20 ? POWER_SUPPLY_STATUS_CHARGING :
	       now.s.ma < -20 ? POWER_SUPPLY_STATUS_DISCHARGING : POWER_SUPPLY_STATUS_NOT_CHARGING;
}

/* A look at everything, the decision, and what follows from it. True if ztOS should hear of it. */
static bool look(void)
{
	const time64_t second = ktime_get_boottime_seconds();
	struct f62_seen s = { .offer_ma = F62_IN_USB };
	struct f62_rules before;
	const char *said;
	int was[4], ok, volts;

	/* these take a fifth of a second. Nobody else uses them, and whoever reads the current need not wait */
	s.warmth = adc_runs() && sensor(1, f62_battery_sensor, &s.battery) && sensor(3, f62_charger_sensor, &s.charger);

	guard(mutex)(&lock);
	before = rules;
	said = now.looks ? reason() : NULL;
	was[0] = status();
	was[1] = percent();
	was[2] = now.s.cable;
	was[3] = now.s.gauge;
	s.seconds = second - now.second;
	dead = false;
	ok = get(CHARGER, INT_OK);
	now.input = get(CHARGER, DTLS_00);
	now.details = get(CHARGER, DTLS_01);
	if (dead) {
		s.cable = now.s.cable;	/* who knows */
	} else {
		s.cable = (now.input >> 5 & 3) >= 2;
		s.not_5v = (now.input >> 5 & 3) == 2;	/* too much for the chip */
		s.sags = s.cable && !(ok & BIT(7));
		s.done = (now.details & 15) == 4;
		s.holds = (now.details & 15) == 2 || (now.details & 15) == 3;
	}
	if (s.cable && !dead) {
		s.offer_ma = offered();
		volts = get(USBC, USBC_STATUS1) >> 4;	/* 4 to 10: 6.5 V and more */
		s.not_5v |= volts >= 4 && volts <= 10;
		dead = false;
	}
	s.gauge = !dead && gauge(&s);

	if (s.cable != now.s.cable)
		soon = 3;	/* what is at the other end is known a second later */
	now.s = s;
	now.second = second;
	now.looks++;
	f62_decide(&rules, &s);
	if (charge) {
		now.refuses = apply();
		now.failures += now.refuses;
		if (!now.refuses && s.warmth)
			tell_gauge(s.battery);
	}
	say(&before, said);
	if (charge && !now.ends && (rules.empty || rules.burning)) {
		now.ends = true;
		__hw_protection_trigger(rules.empty ? "the battery is empty" : "the battery is too hot", 60000, HWPROT_ACT_SHUTDOWN);
	}
	next_look = jiffies + msecs_to_jiffies(every_ms);
	soon -= soon > 0;
	if (said != reason() && !soon)
		soon = 1;	/* what came of it */
	return was[0] != status() || was[1] != percent() || was[2] != s.cable || was[3] != s.gauge || said != reason();
}

static struct power_supply *battery, *charger;

/* Every two seconds only whether the cable is in, one register. */
static void tick(struct work_struct *work)
{
	bool due;

	scoped_guard(mutex, &lock) {
		int input;

		dead = false;
		input = get(CHARGER, DTLS_00);
		due = input < 0 || now.input < 0 || (input ^ now.input) & 0x60 || soon || now.s.sags || time_after_eq(jiffies, next_look);
	}
	if (due && look()) {
		power_supply_changed(battery);
		power_supply_changed(charger);
	}
	queue_delayed_work(system_freezable_wq, to_delayed_work(work), msecs_to_jiffies(min(every_ms, 2000)));
}
static DECLARE_DELAYED_WORK(ticks, tick);

/* --- what ztOS reads --- */

static int seconds(int w, union power_supply_propval *v)
{
	v->intval = w * 45 / 8;		/* 5.625 s */
	return w == 0xffff ? -ENODATA : 0;
}

static int battery_get(struct power_supply *psy, enum power_supply_property p, union power_supply_propval *v)
{
	guard(mutex)(&lock);
	switch (p) {
	case POWER_SUPPLY_PROP_STATUS:
		v->intval = status();
		return 0;
	case POWER_SUPPLY_PROP_PRESENT:
		v->intval = now.s.gauge;
		return 0;
	case POWER_SUPPLY_PROP_TECHNOLOGY:
		v->intval = POWER_SUPPLY_TECHNOLOGY_LION;
		return 0;
	case POWER_SUPPLY_PROP_HEALTH:
		v->intval = !now.s.gauge || !now.s.warmth ? POWER_SUPPLY_HEALTH_UNKNOWN :
			    rules.hot ? POWER_SUPPLY_HEALTH_OVERHEAT :
			    rules.cold ? POWER_SUPPLY_HEALTH_COLD :
			    rules.never_full ? POWER_SUPPLY_HEALTH_SAFETY_TIMER_EXPIRE : POWER_SUPPLY_HEALTH_GOOD;
		return 0;
	case POWER_SUPPLY_PROP_TEMP:
		v->intval = now.s.battery;
		return now.s.warmth ? 0 : -ENODATA;
	default:
		break;
	}
	if (!now.s.gauge)
		return -ENODATA;
	/* zrnperfd looks at the current four times a second */
	if (time_after(jiffies, now.at + HZ / 5)) {
		int mv, ma;

		dead = false;
		mv = word(G_MV);
		ma = word(G_MA);
		if (!dead) {
			now.mv = to_mv(mv);
			now.ma = to_ma(ma);
		}
		now.at = jiffies;
	}
	switch (p) {
	case POWER_SUPPLY_PROP_CAPACITY:
		v->intval = percent();
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_NOW:
		v->intval = now.mv * 1000;
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_AVG:
		v->intval = now.s.mv * 1000;
		return 0;
	case POWER_SUPPLY_PROP_VOLTAGE_OCV:
		v->intval = now.rested_mv * 1000;
		return 0;
	case POWER_SUPPLY_PROP_CURRENT_NOW:	/* more than 0: into the battery */
		v->intval = now.ma * 1000;
		return 0;
	case POWER_SUPPLY_PROP_CURRENT_AVG:
		v->intval = now.s.ma * 1000;
		return 0;
	case POWER_SUPPLY_PROP_CHARGE_NOW:
		v->intval = now.charge * 1000;
		return 0;
	case POWER_SUPPLY_PROP_CHARGE_FULL:
		v->intval = now.full * 1000;
		return 0;
	case POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN:
		v->intval = now.design * 1000;
		return 0;
	case POWER_SUPPLY_PROP_CYCLE_COUNT:
		v->intval = now.cycles;
		return 0;
	case POWER_SUPPLY_PROP_TIME_TO_EMPTY_NOW:
		return seconds(now.to_empty, v);
	case POWER_SUPPLY_PROP_TIME_TO_FULL_NOW:
		return seconds(now.to_full, v);
	default:
		return -EINVAL;
	}
}

static const enum power_supply_property battery_has[] = {
	POWER_SUPPLY_PROP_STATUS, POWER_SUPPLY_PROP_PRESENT, POWER_SUPPLY_PROP_TECHNOLOGY, POWER_SUPPLY_PROP_HEALTH,
	POWER_SUPPLY_PROP_CAPACITY, POWER_SUPPLY_PROP_TEMP,
	POWER_SUPPLY_PROP_VOLTAGE_NOW, POWER_SUPPLY_PROP_VOLTAGE_AVG, POWER_SUPPLY_PROP_VOLTAGE_OCV,
	POWER_SUPPLY_PROP_CURRENT_NOW, POWER_SUPPLY_PROP_CURRENT_AVG,
	POWER_SUPPLY_PROP_CHARGE_NOW, POWER_SUPPLY_PROP_CHARGE_FULL, POWER_SUPPLY_PROP_CHARGE_FULL_DESIGN,
	POWER_SUPPLY_PROP_CYCLE_COUNT, POWER_SUPPLY_PROP_TIME_TO_EMPTY_NOW, POWER_SUPPLY_PROP_TIME_TO_FULL_NOW,
};

static const struct power_supply_desc battery_desc = {
	.name		= "max170xx_battery",	/* ztOS looks for these two names */
	.type		= POWER_SUPPLY_TYPE_BATTERY,
	.properties	= battery_has,
	.num_properties	= ARRAY_SIZE(battery_has),
	.get_property	= battery_get,
	.no_thermal	= true,			/* the heat guard takes every thermal zone for the processor's */
};

static int charger_get(struct power_supply *psy, enum power_supply_property p, union power_supply_propval *v)
{
	guard(mutex)(&lock);
	switch (p) {
	case POWER_SUPPLY_PROP_ONLINE:
		v->intval = now.s.cable;
		return 0;
	case POWER_SUPPLY_PROP_STATUS:
		v->intval = status();
		return 0;
	case POWER_SUPPLY_PROP_CHARGE_TYPE:
		v->intval = status() == POWER_SUPPLY_STATUS_CHARGING ? POWER_SUPPLY_CHARGE_TYPE_STANDARD : POWER_SUPPLY_CHARGE_TYPE_NONE;
		return 0;
	case POWER_SUPPLY_PROP_HEALTH:
		v->intval = now.s.not_5v ? POWER_SUPPLY_HEALTH_OVERVOLTAGE :
			    rules.charger_hot ? POWER_SUPPLY_HEALTH_OVERHEAT : POWER_SUPPLY_HEALTH_GOOD;
		return 0;
	case POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT:
		v->intval = rules.in_ma * 1000;
		break;
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT:
		v->intval = rules.ma * 1000;
		break;
	case POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE:
		v->intval = rules.mv * 1000;
		break;
	case POWER_SUPPLY_PROP_VOLTAGE_NOW:
		v->intval = now.cable_mv * 1000;
		return now.s.gauge ? 0 : -ENODATA;
	case POWER_SUPPLY_PROP_CURRENT_NOW:
		v->intval = now.cable_ma * 1000;
		return now.s.gauge ? 0 : -ENODATA;
	case POWER_SUPPLY_PROP_TEMP:
		v->intval = now.s.charger;
		return now.s.warmth ? 0 : -ENODATA;
	default:
		return -EINVAL;
	}
	return charge ? 0 : -ENODATA;	/* then these are not the chip's */
}

static const enum power_supply_property charger_has[] = {
	POWER_SUPPLY_PROP_ONLINE, POWER_SUPPLY_PROP_STATUS, POWER_SUPPLY_PROP_CHARGE_TYPE, POWER_SUPPLY_PROP_HEALTH,
	POWER_SUPPLY_PROP_INPUT_CURRENT_LIMIT, POWER_SUPPLY_PROP_CONSTANT_CHARGE_CURRENT, POWER_SUPPLY_PROP_CONSTANT_CHARGE_VOLTAGE,
	POWER_SUPPLY_PROP_VOLTAGE_NOW, POWER_SUPPLY_PROP_CURRENT_NOW, POWER_SUPPLY_PROP_TEMP,
};

static const struct power_supply_desc charger_desc = {
	.name		= "max77705-charger",
	.type		= POWER_SUPPLY_TYPE_USB,
	.properties	= charger_has,
	.num_properties	= ARRAY_SIZE(charger_has),
	.get_property	= charger_get,
	.no_thermal	= true,
};

/* --- what f62-battery and the tests read --- */

static int now_get(char *text, const struct kernel_param *kp)
{
	const struct f62_seen *s = &now.s;
	int n;

	guard(mutex)(&lock);
	if (!bus)
		return -ENODEV;
	n = sysfs_emit(text, "why=%d\ntext=%s\nlooks=%u\nfailures=%u\ncable=%d\nnot_5v=%d\nsags=%d\noffer=%d\nchip=%d\n",
		       rules.why, reason(), now.looks, now.failures, s->cable, s->not_5v, s->sags, s->offer_ma, now.details & 15);
	if (s->gauge)
		n += sysfs_emit_at(text, n, "level=%d\nmv=%d\nma=%d\nmv_now=%d\nma_now=%d\ncable_mv=%d\ncable_ma=%d\ncycles=%d\n",
				   s->level, s->mv, s->ma, now.mv, now.ma, now.cable_mv, now.cable_ma, now.cycles);
	if (s->warmth)
		n += sysfs_emit_at(text, n, "battery=%d\ncharger=%d\n", s->battery, s->charger);
	return n + sysfs_emit_at(text, n, "limits=%d %d %d\nwent_in=%lld\n", rules.in_ma, rules.ma, rules.mv, div_s64(rules.went_in, 3600));
}
static const struct kernel_param_ops now_ops = { .get = now_get };
module_param_cb(now, &now_ops, NULL, 0444);
MODULE_PARM_DESC(now, "the last look and what was decided; mA, mV, 0.1 %, 0.1 C");

/* Only registers that do not change by being read. */
static int registers_get(char *text, const struct kernel_param *kp)
{
	static const u8 gauge_has[] = {
		0x00, 0x03, 0x05, 0x06, 0x08, 0x09, 0x0a, 0x0b, 0x10, 0x11, 0x17, 0x18, 0x19, 0x1d, 0x20, 0x21, 0x23, 0x35, 0x3a,
		0x43, 0x4b, 0x4d, 0xb1, 0xb3, 0xbb, 0xd0, 0xfb, 0xff
	};
	int n = 0, i;

	guard(mutex)(&lock);
	if (!bus)
		return -ENODEV;
	dead = false;
	for (i = 0xb1; i <= CNFG_12; i++)
		if (i != 0xb6)
			n += sysfs_emit_at(text, n, "charger %02x %02x\n", i, get(CHARGER, i) & 0xff);
	for (i = USBC_STATUS1; i <= 0x0b; i++)
		n += sysfs_emit_at(text, n, "usbc %02x %02x\n", i, get(USBC, i) & 0xff);
	for (i = 0; i < ARRAY_SIZE(gauge_has); i++)
		n += sysfs_emit_at(text, n, "gauge %02x %04x\n", gauge_has[i], word(gauge_has[i]) & 0xffff);
	for (i = 0; i < 2; i++)
		n += sysfs_emit_at(text, n, "gate %d %08x\n", i, readl(gates + 4 * i));
	for (i = 0; adc_runs() && i <= ADC_INT_ST; i += 4)
		n += sysfs_emit_at(text, n, "adc %02x %08x\n", i, readl(adc + i));
	return dead ? -EIO : n;
}
static const struct kernel_param_ops registers_ops = { .get = registers_get };
module_param_cb(registers, &registers_ops, NULL, 0400);
MODULE_PARM_DESC(registers, "the chip's registers as they are now, hexadecimal");

/* --- start and end --- */

static void leave(bool off)
{
	cancel_delayed_work_sync(&ticks);
	guard(mutex)(&lock);
	if (!charge)
		return;
	dead = false;
	put(CNFG_06, 0x0c, 0x0c);
	put(CNFG_00, 0x0f | WATCHDOG, MODE_OFF);
	put(CNFG_09, 0x7f, 0x0f);	/* 400 mA */
	put(CNFG_12, 0x18, 0);		/* 4.5 V */
	if (off)
		put(CNFG_03, 0x40, 0x40);	/* the battery takes itself off below 2.6 V */
	pr_info("charging is off, the chip is as the boot loader wants it%s\n", dead ? ", or not: it does not answer" : "");
}

static int going_down(struct notifier_block *nb, unsigned long what, void *data)
{
	leave(true);
	return NOTIFY_DONE;
}
static struct notifier_block reboot = { .notifier_call = going_down };

static struct i2c_adapter *find_bus(void)
{
	struct device_node *np;
	struct resource r;

	for_each_compatible_node(np, NULL, "samsung,exynosautov9-hsi2c")
		if (!of_address_to_resource(np, 0, &r) && r.start == BUS) {
			struct i2c_adapter *a = of_get_i2c_adapter_by_node(np);

			of_node_put(np);
			return a;
		}
	return NULL;
}

static void forget(void)
{
	guard(mutex)(&lock);
	if (gates)
		iounmap(gates);
	if (adc)
		iounmap(adc);
	i2c_unregister_device(owned[0]);
	i2c_unregister_device(owned[1]);
	i2c_put_adapter(bus);
	bus = NULL;
}

static int __init f62_battery_init(void)
{
	struct i2c_adapter *a;
	int ret, i;

	if (!of_machine_is_compatible("samsung,f62"))
		return -ENODEV;
	if (end_mv < F62_END_LEAST || end_mv > F62_END_MOST || most_in < 100 || most_in > F62_IN_MOST ||
	    most_ma < 100 || most_ma > F62_MA_MOST || every_ms < 100 || every_ms > 20000) {
		pr_err("a setting is outside of what this battery allows\n");
		return -EINVAL;
	}
	a = find_bus();
	if (!a) {
		pr_err("the chip's bus is not there, i2c-exynos5.ko has to be loaded first\n");
		return -ENODEV;
	}
	scoped_guard(mutex, &lock) {
		bus = a;
		gates = ioremap(cmgp + GATES, 8);
		adc = ioremap(cmgp + ADC, 0x20);
		for (i = 0; i < 2; i++) {	/* fails if another driver has them */
			owned[i] = i2c_new_dummy_device(bus, i ? CHARGER : GAUGE);
			if (IS_ERR(owned[i])) {
				ret = PTR_ERR(owned[i]);
				owned[i] = NULL;
				pr_err("no way to the chip (%d)\n", ret);
				goto fail;
			}
		}
		ret = -ENOMEM;
		if (!gates || !adc)
			goto fail;
		ret = get(CHARGER, DTLS_00);
		if (ret < 0) {
			pr_err("the charger does not answer\n");
			goto fail;
		}
		rules = (struct f62_rules){ .end_mv = end_mv, .most_in = most_in, .most_ma = most_ma, .why = F62_NO_CABLE };
		f62_begin(&rules);
		now.second = ktime_get_boottime_seconds();
	}
	look();
	/* these two ask for the values at once */
	battery = power_supply_register(&owned[0]->dev, &battery_desc, NULL);
	if (IS_ERR(battery)) {
		ret = PTR_ERR(battery);
		goto fail_off;
	}
	charger = power_supply_register(&owned[1]->dev, &charger_desc, NULL);
	if (IS_ERR(charger)) {
		ret = PTR_ERR(charger);
		power_supply_unregister(battery);
		goto fail_off;
	}
	register_reboot_notifier(&reboot);
	queue_delayed_work(system_freezable_wq, &ticks, HZ);
	pr_info("%s\n", charge ? "it charges the battery" : "nothing is written to the chip (charge=0)");
	return 0;

fail_off:
	leave(false);
fail:
	forget();
	return ret;
}

static void __exit f62_battery_exit(void)
{
	unregister_reboot_notifier(&reboot);
	leave(false);
	power_supply_unregister(charger);
	power_supply_unregister(battery);
	forget();
}

module_init(f62_battery_init);
module_exit(f62_battery_exit);

MODULE_DESCRIPTION("Battery level and charging of the Galaxy F62");
MODULE_LICENSE("GPL");
