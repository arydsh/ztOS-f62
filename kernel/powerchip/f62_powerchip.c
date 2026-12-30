// SPDX-License-Identifier: GPL-2.0
/*
 * Two small parts of the Galaxy F62's main power chip, an S2MPS19: its clock, which goes on
 * while the phone is off, and the supply of the vibration motor.
 *
 * Only the phone's power processor (APM) talks to the chip. A request is a message on
 * channel 2 of its firmware, which Linux's acpm-protocol sends, as for the processor's
 * speed on channel 0. The chip feeds everything in the phone, and a wrong value in it can
 * destroy some of that. So this is not a driver for the chip: the three functions below
 * are all that asks for something, each for its few registers.
 *
 * The clock counts in UTC, as Android left it. When the battery was quite empty it has
 * lost the time, and says so; it is then set up as Samsung's driver does it, the next time
 * somebody sets it. Its alarms are left alone: this phone does not sleep so deeply that
 * one would have to wake it.
 *
 * The motor knows on and off, no strength. It takes a while to get going, and nobody would
 * feel the 7 to 40 ms ztOS asks for when a key is touched. So it runs on for a time that
 * depends on the strength asked for, spin_ms at full strength. It never runs for more than
 * five seconds.
 *
 * Registers and the order of the steps are those of Samsung's drivers rtc-s2mps19.c,
 * s2mps19_regulator.c and dc_vibrator.c in github.com/LineageOS/
 * android_kernel_samsung_exynos9820 (a412cfa), the voltage that of the F62's device tree.
 */
#include <linux/bitfield.h>
#include <linux/delay.h>
#include <linux/firmware/samsung/exynos-acpm-protocol.h>
#include <linux/input.h>
#include <linux/jiffies.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/platform_device.h>
#include <linux/rtc.h>
#include <linux/workqueue.h>

/* the parts of the chip a message can be for, and their registers */
enum { TOP, SUPPLIES, CLOCK };
#define CHIP_ID		0x00			/* TOP */
#define MOTOR		0x60			/* SUPPLIES: LDO27M, "VDD_MOTOR_3P3" */
#define  MOTOR_ON	GENMASK(7, 6)
#define  MOTOR_VOLTS	GENMASK(5, 0)		/* 1.8 V and 25 mV for each count */
#define  MOTOR_3V3	60
#define CLOCK_CTRL	0x00			/* CLOCK */
#define  CTRL_BCD	BIT(0)
#define  CTRL_24_HOURS	BIT(1)
#define CLOCK_UPDATE	0x02
#define  READ_TIME	BIT(0)			/* take the time down to the registers */
#define  WRITE_TIME	BIT(1)			/* take it from there */
#define CLOCK_CAPSEL	0x03
#define  CAPSEL_SET	GENMASK(7, 4)		/* zero after the chip has lost everything */
#define CLOCK_SECONDS	0x05			/* and minutes, hours, weekday, day, month, year */
#define TIME_REGS	7
#define  HOUR		GENMASK(4, 0)
#define  HOUR_PM	BIT(6)

#define LONGEST		(5 * HZ)		/* the motor runs, whatever anybody asks for */

struct powerchip {
	struct device *dev;
	struct acpm_handle *apm;
	u32 channel;
	struct mutex clock;		/* taking the time down and reading it are two steps */
	bool lost;			/* it does not know the time */
	unsigned int refused;		/* how often in a row it could not be set */
	struct input_dev *input;
	struct delayed_work motor;
	bool run;			/* what is wanted, and */
	bool running;			/* what is */
	unsigned int stay;		/* so many ms after it is not wanted any more */
	unsigned long until;
};

static unsigned int spin_ms = 45;
module_param(spin_ms, uint, 0644);
MODULE_PARM_DESC(spin_ms, "the motor runs on for so many ms after a pulse of full strength, less after a weaker one");

static unsigned int pulses, faults;
module_param(pulses, uint, 0444);
MODULE_PARM_DESC(pulses, "how often the motor was switched on");
module_param(faults, uint, 0444);
MODULE_PARM_DESC(faults, "how often the chip did not do what it was asked");

/* --- all that is ever asked of the chip --- */

static int fault(struct powerchip *c, int ret, const char *what)
{
	if (ret) {
		faults++;
		dev_err_ratelimited(c->dev, "could not %s (%d)\n", what, ret);
	}
	return ret;
}

static int clock_read(struct powerchip *c, u8 reg, u8 *to, u8 n)
{
	return fault(c, c->apm->ops->pmic.bulk_read(c->apm, c->channel, CLOCK, reg, 0, n, to), "read the clock");
}

static int clock_write(struct powerchip *c, const u8 *time, u8 ctrl_update)
{
	const struct acpm_pmic_ops *ask = &c->apm->ops->pmic;
	int ret;

	if (time)
		ret = ask->bulk_write(c->apm, c->channel, CLOCK, CLOCK_SECONDS, 0, TIME_REGS, time);
	else if (ctrl_update)
		ret = ask->update_reg(c->apm, c->channel, CLOCK, CLOCK_UPDATE, 0, ctrl_update, ctrl_update);
	else	/* as when Samsung's driver finds that the chip has lost everything */
		ret = ask->write_reg(c->apm, c->channel, CLOCK, CLOCK_CTRL, 0, CTRL_24_HOURS) ?:
		      ask->update_reg(c->apm, c->channel, CLOCK, CLOCK_CAPSEL, 0, CAPSEL_SET, CAPSEL_SET);
	if (!ret)
		usleep_range(1000, 1200);
	return fault(c, ret, "set the clock");
}

static int motor_supply(struct powerchip *c, u8 value, u8 mask)
{
	return fault(c, c->apm->ops->pmic.update_reg(c->apm, c->channel, SUPPLIES, MOTOR, 0, value, mask), "switch the motor");
}

/* --- the clock --- */

static int clock_get(struct powerchip *c, struct rtc_time *tm)
{
	u8 t[TIME_REGS];
	int ret = clock_write(c, NULL, READ_TIME) ?: clock_read(c, CLOCK_SECONDS, t, sizeof(t));

	if (ret)
		return ret;
	*tm = (struct rtc_time) {
		.tm_sec = t[0] & 0x7f, .tm_min = t[1] & 0x7f, .tm_hour = t[2] & HOUR, .tm_wday = t[3] & 0x7f ? __ffs(t[3] & 0x7f) : 0,
		.tm_mday = t[4] & 0x1f, .tm_mon = (t[5] & 0xf) - 1, .tm_year = (t[6] & 0x7f) + 100,
	};
	return rtc_valid_tm(tm);
}

static int read_time(struct device *dev, struct rtc_time *tm)
{
	struct powerchip *c = dev_get_drvdata(dev);

	guard(mutex)(&c->clock);
	return c->lost ? -EINVAL : clock_get(c, tm);
}

/* The kernel sets it every eleven minutes once it has the time from the network. After an
 * error it would try again each second for ever, unless that error is ENODEV. */
static int set_time(struct device *dev, struct rtc_time *tm)
{
	struct powerchip *c = dev_get_drvdata(dev);
	struct rtc_time is;
	u8 t[TIME_REGS];
	int ret;

	rtc_time64_to_tm(rtc_tm_to_time64(tm), &is);	/* the day of the week can be missing */
	t[0] = is.tm_sec;
	t[1] = is.tm_min;
	t[2] = is.tm_hour | (is.tm_hour >= 12 ? HOUR_PM : 0);
	t[3] = 1 << is.tm_wday;
	t[4] = is.tm_mday;
	t[5] = is.tm_mon + 1;
	t[6] = is.tm_year - 100;

	guard(mutex)(&c->clock);
	if (c->refused >= 3)
		return -ENODEV;
	ret = (c->lost ? clock_write(c, NULL, 0) : 0) ?: clock_write(c, t, 0) ?: clock_write(c, NULL, WRITE_TIME) ?: clock_get(c, &is);
	if (!ret && abs(rtc_tm_sub(&is, tm)) > 2)
		ret = fault(c, -EIO, "find the time in the clock that was put there");
	if (ret) {
		if (++c->refused == 3)
			dev_err(dev, "the clock is not set any more\n");
		return ret;
	}
	c->refused = 0;
	c->lost = false;
	return 0;
}

static const struct rtc_class_ops clock_ops = { .read_time = read_time, .set_time = set_time };

static int clock_start(struct powerchip *c)
{
	struct rtc_device *rtc;
	u8 is[4];

	mutex_init(&c->clock);
	if (clock_read(c, CLOCK_CTRL, is, sizeof(is)))
		return -EIO;
	c->lost = (is[CLOCK_CTRL] & (CTRL_24_HOURS | CTRL_BCD)) != CTRL_24_HOURS || (is[CLOCK_CAPSEL] & CAPSEL_SET) != CAPSEL_SET;
	if (c->lost)
		dev_warn(c->dev, "the clock has lost the time (%02x %02x)\n", is[CLOCK_CTRL], is[CLOCK_CAPSEL]);
	rtc = devm_rtc_allocate_device(c->dev);
	if (IS_ERR(rtc))
		return PTR_ERR(rtc);
	rtc->ops = &clock_ops;
	rtc->range_min = RTC_TIMESTAMP_BEGIN_2000;
	rtc->range_max = RTC_TIMESTAMP_END_2099;
	clear_bit(RTC_FEATURE_ALARM, rtc->features);
	clear_bit(RTC_FEATURE_UPDATE_INTERRUPT, rtc->features);
	return devm_rtc_register_device(rtc);
}

/* --- the motor --- */

static void motor_work(struct work_struct *work)
{
	struct powerchip *c = container_of(to_delayed_work(work), struct powerchip, motor);
	bool run = READ_ONCE(c->run) && !(c->running && time_after_eq(jiffies, c->until));

	if (run != c->running) {
		if (motor_supply(c, run ? MOTOR_ON : 0, MOTOR_ON)) {
			if (!run)	/* it must not go on for ever */
				mod_delayed_work(system_highpri_wq, &c->motor, HZ / 5);
			return;
		}
		c->running = run;
		pulses += run;
		c->until = jiffies + LONGEST;
	}
	if (run)
		queue_delayed_work(system_highpri_wq, &c->motor, max_t(long, c->until - jiffies, 0));
}

/* The input layer calls this when a pulse begins and when it ends. It must not wait. */
static int play(struct input_dev *input, void *data, struct ff_effect *effect)
{
	struct powerchip *c = input_get_drvdata(input);
	unsigned int strength = max(effect->u.rumble.strong_magnitude, effect->u.rumble.weak_magnitude);

	if (strength)
		c->stay = min(spin_ms, 500u) * strength / 0xffff;
	WRITE_ONCE(c->run, strength);
	mod_delayed_work(system_highpri_wq, &c->motor, strength ? 0 : msecs_to_jiffies(c->stay));
	return 0;
}

static void motor_stop(void *data)
{
	struct powerchip *c = data;

	WRITE_ONCE(c->run, false);
	cancel_delayed_work_sync(&c->motor);
	if (c->running)
		motor_supply(c, 0, MOTOR_ON);
	c->running = false;
}

static int motor_start(struct powerchip *c)
{
	int ret;

	/* it may still run from before a restart, or have another voltage after a real start */
	ret = motor_supply(c, 0, MOTOR_ON) ?: motor_supply(c, MOTOR_3V3, MOTOR_VOLTS);
	if (ret)
		return ret;
	INIT_DELAYED_WORK(&c->motor, motor_work);
	ret = devm_add_action_or_reset(c->dev, motor_stop, c);
	if (ret)
		return ret;
	c->input = devm_input_allocate_device(c->dev);
	if (!c->input)
		return -ENOMEM;
	c->input->name = "f62-vibrator";
	input_set_drvdata(c->input, c);
	input_set_capability(c->input, EV_FF, FF_RUMBLE);
	return input_ff_create_memless(c->input, NULL, play) ?: input_register_device(c->input);
}

/* --- */

static int powerchip_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct powerchip *c;
	int clock, motor;
	u8 id;

	c = devm_kzalloc(dev, sizeof(*c), GFP_KERNEL);
	if (!c)
		return -ENOMEM;
	c->dev = dev;
	platform_set_drvdata(pdev, c);
	if (of_property_read_u32(dev->of_node, "ztos,acpm-channel", &c->channel))
		return dev_err_probe(dev, -EINVAL, "no channel\n");
	c->apm = devm_acpm_get_by_node(dev, dev->parent->of_node);
	if (IS_ERR(c->apm))
		return dev_err_probe(dev, PTR_ERR(c->apm), "no way to the firmware\n");
	if (fault(c, c->apm->ops->pmic.read_reg(c->apm, c->channel, TOP, CHIP_ID, 0, &id), "read the chip's number"))
		return -EIO;
	clock = clock_start(c);
	motor = motor_start(c);
	dev_info(dev, "chip %02x: clock %s, motor %s\n", id, clock ? "off" : "on", motor ? "off" : "on");
	return clock && motor ? clock : 0;
}

/* before the phone is off or starts again: the supply would stay as it is */
static void powerchip_shutdown(struct platform_device *pdev)
{
	struct powerchip *c = platform_get_drvdata(pdev);

	if (c->input)
		motor_stop(c);
}

static const struct of_device_id powerchip_match[] = {
	{ .compatible = "ztos,f62-powerchip" },
	{ }
};
MODULE_DEVICE_TABLE(of, powerchip_match);

static struct platform_driver powerchip_driver = {
	.probe = powerchip_probe,
	.shutdown = powerchip_shutdown,
	.driver = { .name = "f62-powerchip", .of_match_table = powerchip_match },
};
module_platform_driver(powerchip_driver);

MODULE_DESCRIPTION("Galaxy F62: the clock and the vibration motor");
MODULE_LICENSE("GPL");
