// SPDX-License-Identifier: GPL-2.0
/*
 * A stand-in for the F62's touchscreen and its bus, for run-emulator.py --touch. What is
 * on the other bus, the battery's, is in battery-chip.c.
 *
 * It takes the place of i2c-exynos5.ko in the emulated phone: same name, same
 * driver name, same device tree nodes. What is above it is the real thing:
 * ztouch, the kernel's touchscreen driver, ztouchtest.
 *
 * The chip does what the S6SY771 does as far as that driver can see: silent
 * without power and for 60 ms after a start, then one start message waiting to be
 * read, a restart on command 0x12, touches only while the driver has sensing on.
 * Command 0xe4 is taken for normal mode only: Samsung's driver never sends sleep
 * mode, the kernel's does while it is detached unless ztouch prevents it.
 *
 * In /sys/module/i2c_exynos5/parameters:
 *   power   1 while both supplies are on (fake-power.sh writes it)
 *   deaf    stay silent after this many of the next starts
 *   state   register 0x55: 32 its own program runs, 16 it is in its boot loader
 *   touch   "<finger> <1 down, 2 moved, 3 up> <x> <y>" makes a touch
 */
#include <linux/i2c.h>
#include <linux/interrupt.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/platform_device.h>

#define EVENTS	32
#define SIZE	8

static DEFINE_MUTEX(lock);
static struct i2c_adapter *bus;
static u8 queue[EVENTS][SIZE];
static int queued, deaf, state = 0x20;
static bool power, silent, sensing;
static ktime_t ready;

module_param(deaf, int, 0644);
module_param(state, int, 0644);

static void start(void)
{
	silent = deaf > 0;
	if (silent)
		deaf--;
	sensing = false;
	ready = ktime_add_ms(ktime_get(), 60);
	memset(queue, 0, sizeof(queue));
	queue[0][0] = 2 << 2 | 1;	/* status, information; byte 1 is 0: start complete */
	queued = 1;
}

static int power_set(const char *val, const struct kernel_param *kp)
{
	bool was = power;
	int ret;

	guard(mutex)(&lock);
	ret = param_set_bool(val, kp);
	if (!ret && power && !was)
		start();
	return ret;
}
static const struct kernel_param_ops power_ops = { .set = power_set, .get = param_get_bool };
module_param_cb(power, &power_ops, &power, 0644);

/* the first events that are waiting, each told how many are left behind it */
static void take(u8 *buf, int len)
{
	int n;

	for (memset(buf, 0, len); len >= SIZE && queued; buf += SIZE, len -= SIZE) {
		memcpy(buf, queue[0], SIZE);
		queued--;
		buf[7] |= queued;
		for (n = 0; n < queued; n++)
			memcpy(queue[n], queue[n + 1], SIZE);
	}
}

int battery_xfer(struct i2c_msg *msg, int num);

static int xfer(struct i2c_adapter *a, struct i2c_msg *msg, int num)
{
	static const u8 id[] = { 0xac, 0x77, 0x10, 0x01, 0x00 }, devid[] = { 0x00, 0x77, 0x10 };
	static const u8 panel[] = { 0x0f, 0xff, 0x0f, 0xff, 0, 0, 0, 0, 16, 34, 0 };
	u8 *in = num > 1 ? msg[1].buf : NULL;
	int len = num > 1 ? msg[1].len : 0;

	if (a != bus)
		return battery_xfer(msg, num);
	guard(mutex)(&lock);
	if (msg[0].addr != 0x48)
		return -ENXIO;
	if (!power || silent || ktime_before(ktime_get(), ready))
		return -ETIMEDOUT;
	if (msg[0].flags & I2C_M_RD || !msg[0].len || (in && !(msg[1].flags & I2C_M_RD)))
		return -EIO;
	switch (msg[0].buf[0]) {
	case 0x10:
	case 0x11:
		sensing = msg[0].buf[0] == 0x10;
		break;
	case 0x12:
		start();
		break;
	case 0x21:
		memset(in, 0x80, len);
		break;
	case 0x22:
		memcpy(in, id, min_t(int, len, sizeof(id)));
		break;
	case 0x23:
		memcpy(in, panel, min_t(int, len, sizeof(panel)));
		break;
	case 0x30:
		break;
	case 0x52:
		memcpy(in, devid, min_t(int, len, sizeof(devid)));
		break;
	case 0x55:
		memset(in, state, len);
		break;
	case 0x60:
	case 0x61:
		take(in, len);
		break;
	case 0xe4:
		if (msg[0].len == 2 && !msg[0].buf[1])
			break;
		fallthrough;
	default:
		pr_err("touch-chip: command %#x is not one the driver or ztouch should send\n", msg[0].buf[0]);
		return -EIO;
	}
	return num;
}

static u32 functions(struct i2c_adapter *a)
{
	return I2C_FUNC_I2C | I2C_FUNC_SMBUS_EMUL;
}
static const struct i2c_algorithm algorithm = { .xfer = xfer, .functionality = functions };

/* the interrupt line does not exist here: wake the driver's own handler */
static int ring(struct device *dev, void *data)
{
	struct i2c_client *c = i2c_verify_client(dev);

	if (c && c->addr == 0x48 && i2c_get_clientdata(c))
		irq_wake_thread(c->irq, i2c_get_clientdata(c));
	return 0;
}

static int touch_set(const char *val, const struct kernel_param *kp)
{
	unsigned int finger, what, x, y;
	u8 *e;

	if (sscanf(val, "%u %u %u %u", &finger, &what, &x, &y) != 4)
		return -EINVAL;
	scoped_guard(mutex, &lock) {
		if (!bus || !power || !sensing || queued == EVENTS)
			return -EAGAIN;
		e = queue[queued++];
		e[0] = what << 6 | (finger + 1) << 2;
		e[1] = x >> 4;
		e[2] = y >> 4;
		e[3] = (x & 15) << 4 | (y & 15);
		e[4] = e[5] = 5;
		e[6] = 30;
		/* "max energy": without the S10 port's patch-touch-events.py the
		 * driver takes it for 32 more events and drops them all */
		e[7] = 1 << 5;
	}
	device_for_each_child(&bus->dev, NULL, ring);
	return 0;
}
static const struct kernel_param_ops touch_ops = { .set = touch_set };
module_param_cb(touch, &touch_ops, NULL, 0200);

static int bus_probe(struct platform_device *pdev)
{
	struct i2c_adapter *a = devm_kzalloc(&pdev->dev, sizeof(*a), GFP_KERNEL);

	if (!a)
		return -ENOMEM;
	a->owner = THIS_MODULE;
	a->algo = &algorithm;
	a->dev.parent = &pdev->dev;
	a->dev.of_node = pdev->dev.of_node;
	strscpy(a->name, "touch-chip", sizeof(a->name));
	if (pdev->resource[0].start == 0x104b0000)
		bus = a;
	return devm_i2c_add_adapter(&pdev->dev, a);
}

static const struct of_device_id match[] = {
	{ .compatible = "samsung,exynosautov9-hsi2c" },
	{ }
};
MODULE_DEVICE_TABLE(of, match);

static struct platform_driver chip_driver = {
	.probe = bus_probe,
	.driver = { .name = "exynos5-hsi2c", .of_match_table = match },
};
module_platform_driver(chip_driver);

MODULE_DESCRIPTION("Stand-in for the F62's touchscreen, for tests only");
MODULE_LICENSE("GPL");
