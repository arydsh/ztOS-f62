// SPDX-License-Identifier: GPL-2.0-only
/*
 * f62_cpufreq: the speed of the Galaxy F62's processor (Exynos 9825).
 *
 * Adapted from zt_cpufreq_exynos9820.c of the Galaxy S10 port, by x13alx with Claude
 * (github.com/x13alx/ztOS-beyond1lte f7c94c8). From there:
 *   - the speeds are read from the table of the phone's own power firmware (APM), see
 *     zt-dvfs-table.h, never copied from another phone;
 *   - a request is one message, {domain, kHz, 0, 0}, as Samsung's kernel sends it. The
 *     firmware picks the voltage. No voltage is ever sent, and no other request;
 *   - the speed at the start is read from the PLL, not requested. If it is not one of the
 *     table, the driver does not start;
 *   - after a request the PLL is read back.
 *
 * What the F62 needs differently:
 *   - its own limits (`known`), from its own device tree. Samsung runs the big cores faster
 *     than that only with a guard against too much current, which Linux does not have;
 *   - speeds above the ones S-Boot leaves need the heat guard's permission, renewed all the
 *     time through the parameter limit_khz (ztos/zguard.c does it four times a second).
 *     Without a guard, or when it falls silent, the driver goes back to S-Boot's speeds;
 *   - after five failed requests in a row, or many in between, it asks for nothing more;
 *   - before a restart it sets S-Boot's speeds.
 *
 * Nothing is sent unless the parameter `send` is 1. Without it the driver only acts as if.
 */

#include <linux/cpu.h>
#include <linux/cpufreq.h>
#include <linux/cpumask.h>
#include <linux/firmware/samsung/exynos-acpm-protocol.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/ktime.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/platform_device.h>
#include <linux/pm_qos.h>
#include <linux/units.h>
#include <linux/workqueue.h>

#include "zt-dvfs-table.h"

/* All that may ever be asked for. The device tree only says where things are. */
static const struct {
	const char *name;
	unsigned int domain, min, max;	/* the firmware's number for it, kHz */
} known[] = {
	{ "small", 2, 442000, 1950000 },
	{ "middle", 3, 507000, 2400000 },
	{ "big", 4, 520000, 2080000 },
};

#define CLUSTERS	ARRAY_SIZE(known)
#define PATIENCE	(3 * HZ)	/* this long without a word from the heat guard */
#define FAILED		5		/* a failed request weighs as much as five good ones */
#define GIVE_UP		(5 * FAILED)

struct cluster {
	unsigned int domain, min, max;
	const char *name;
	cpumask_t cpus;
	void __iomem *pll;	/* PLL_CON0 */
	void __iomem *pll_mux;	/* if there is one: bit 0 set means pll_alt runs */
	void __iomem *pll_alt;
	struct zt_dvfs_levels lv;
	struct cpufreq_frequency_table table[ZT_DVFS_MAX_LV + 1];
	unsigned int cur;	/* kHz, under send_lock */
	struct freq_qos_request heat;	/* the most the heat guard allows, under limit_lock */
	unsigned int allowed;	/* kHz, its value */
};

struct f62_cpufreq {
	struct device *dev;
	struct acpm_handle *handle;
	u32 chan;
	void __iomem *fvmap;
	struct cluster cl[CLUSTERS];
};

static struct f62_cpufreq *f62;		/* one phone, one processor */
static DEFINE_MUTEX(life_lock);		/* it neither starts nor ends while `send` is changed */
static DEFINE_MUTEX(limit_lock);
static DEFINE_MUTEX(send_lock);		/* one request at a time */
static unsigned int trouble;		/* FAILED more with each failure, 1 less with each success */

static bool send;
static bool stopped;
module_param(stopped, bool, 0444);
MODULE_PARM_DESC(stopped, "too many requests failed, nothing is sent any more (send = 0, then 1, tries again)");
static unsigned int slowest_us;
module_param(slowest_us, uint, 0444);
MODULE_PARM_DESC(slowest_us, "the longest a good request took, until the PLL had followed");

static unsigned int read_word(void *ctx, unsigned int off)
{
	return readl((void __iomem *)ctx + off);
}

/* what the PLL that drives these cores runs at, 0 if that makes no sense */
static unsigned int measure(const struct cluster *c)
{
	void __iomem *r = c->pll;

	if (c->pll_mux && (readl(c->pll_mux) & 1))
		r = c->pll_alt;
	return zt_dvfs_pll_khz(readl(r));
}

/* 2 400 000 kHz is not a multiple of 26 MHz / 3: the PLL then says 2 400 666 */
static bool same(unsigned int a, unsigned int b)
{
	return abs_diff(a, b) <= b / 200;
}

/* the level the PLL is at, 0 if it is at none */
static unsigned int measured_level(const struct cluster *c)
{
	unsigned int khz = measure(c), k;

	for (k = 0; k < c->lv.n; k++)
		if (same(khz, c->lv.khz[k]))
			return c->lv.khz[k];
	return 0;
}

static struct cluster *cluster_of(unsigned int cpu)
{
	unsigned int i;

	for (i = 0; f62 && i < CLUSTERS; i++)
		if (cpumask_test_cpu(cpu, &f62->cl[i].cpus))
			return &f62->cl[i];
	return NULL;
}

/* one request to the firmware, then a look at the PLL; under send_lock */
static int ask(struct cluster *c, unsigned int khz)
{
	unsigned int got = 0, level;
	ktime_t begin = ktime_get();
	int ret;

	if (stopped)
		return 0;	/* c->cur stays what it is */
	ret = f62->handle->ops->dvfs.set_rate(f62->handle, f62->chan, c->domain,
					      (unsigned long)khz * HZ_PER_KHZ);
	if (!ret && !read_poll_timeout(measure, got, same(got, khz), 50, 2000, false, c)) {
		c->cur = khz;
		slowest_us = max(slowest_us, (unsigned int)ktime_us_delta(ktime_get(), begin));
		if (trouble)
			trouble--;
		return 0;
	}
	got = measure(c);
	level = measured_level(c);
	if (level)
		c->cur = level;
	dev_err(f62->dev, "%s: asked for %u kHz (%d), the PLL is at %u kHz\n", c->name, khz, ret, got);
	trouble += FAILED;
	if (trouble >= GIVE_UP) {
		stopped = true;
		dev_err(f62->dev, "too many failed requests: nothing more is asked for\n");
	}
	return ret ?: -EIO;
}

/* --- the parameters --- */

/*
 * While nothing was sent, c->cur was only what the governor wished for. The cpufreq core
 * does not ask again for a speed it believes is there, so what differs is sent now.
 */
static void catch_up(void)
{
	unsigned int i;

	guard(mutex)(&life_lock);
	for (i = 0; f62 && i < CLUSTERS; i++) {
		struct cluster *c = &f62->cl[i];
		unsigned int cpu = cpumask_any_and(&c->cpus, cpu_online_mask);
		struct cpufreq_policy *policy = cpu < nr_cpu_ids ? cpufreq_cpu_get(cpu) : NULL;

		if (!policy)	/* all off: f62_init reads the PLL when one comes back */
			continue;
		down_write(&policy->rwsem);
		mutex_lock(&send_lock);
		if (!same(measure(c), c->cur))
			ask(c, c->cur);
		mutex_unlock(&send_lock);
		up_write(&policy->rwsem);
		cpufreq_cpu_put(policy);
	}
}

static int send_set(const char *text, const struct kernel_param *kp)
{
	bool before = READ_ONCE(send);
	int ret = param_set_bool(text, kp);

	if (!ret && !before && READ_ONCE(send)) {
		mutex_lock(&send_lock);
		trouble = 0;
		stopped = false;
		mutex_unlock(&send_lock);
		catch_up();
	}
	return ret;
}

static const struct kernel_param_ops send_ops = { .set = send_set, .get = param_get_bool };
module_param_cb(send, &send_ops, &send, 0644);
MODULE_PARM_DESC(send, "1: send the requests to the power firmware (0: only act as if)");

static void allow(struct cluster *c, unsigned int khz)	/* under limit_lock */
{
	c->allowed = khz;
	if (freq_qos_request_active(&c->heat))
		freq_qos_update_request(&c->heat, khz);
}

static void guard_silent(struct work_struct *work)
{
	bool lowered = false;
	unsigned int i;

	guard(mutex)(&limit_lock);
	for (i = 0; f62 && i < CLUSTERS; i++) {
		struct cluster *c = &f62->cl[i];

		if (c->allowed <= c->lv.init_khz)
			continue;
		allow(c, c->lv.init_khz);
		lowered = true;
	}
	if (lowered)
		dev_warn(f62->dev, "no word from the heat guard: back to the speeds of the start\n");
}
static DECLARE_DELAYED_WORK(silence, guard_silent);

static int limit_set(const char *text, const struct kernel_param *kp)
{
	unsigned int khz[CLUSTERS], i;
	char more;

	BUILD_BUG_ON(CLUSTERS != 3);
	if (sscanf(text, "%u %u %u %c", &khz[0], &khz[1], &khz[2], &more) != 3)
		return -EINVAL;
	guard(mutex)(&limit_lock);
	if (!f62)
		return -ENODEV;
	for (i = 0; i < CLUSTERS; i++)
		allow(&f62->cl[i], clamp(khz[i], f62->cl[i].min, f62->cl[i].max));
	mod_delayed_work(system_highpri_wq, &silence, PATIENCE);
	return 0;
}

static int limit_get(char *text, const struct kernel_param *kp)
{
	guard(mutex)(&limit_lock);
	if (!f62)
		return -ENODEV;
	return sysfs_emit(text, "%u %u %u\n", f62->cl[0].allowed, f62->cl[1].allowed, f62->cl[2].allowed);
}

static const struct kernel_param_ops limit_ops = { .set = limit_set, .get = limit_get };
module_param_cb(limit_khz, &limit_ops, NULL, 0644);
MODULE_PARM_DESC(limit_khz, "the most the small, middle and big cores may run at; the heat guard renews it");

/* A group whose cores are all off may have no power: its registers are left alone then. */
static int now_get(char *text, const struct kernel_param *kp)
{
	unsigned int khz[CLUSTERS] = {}, i;

	guard(cpus_read_lock)();	/* before limit_lock, as f62_init has it when a core comes on */
	guard(mutex)(&limit_lock);
	if (!f62)
		return -ENODEV;
	for (i = 0; i < CLUSTERS; i++)
		if (cpumask_intersects(&f62->cl[i].cpus, cpu_online_mask))
			khz[i] = measure(&f62->cl[i]);
	return sysfs_emit(text, "%u %u %u\n", khz[0], khz[1], khz[2]);
}

static const struct kernel_param_ops now_ops = { .get = now_get };
module_param_cb(now_khz, &now_ops, NULL, 0444);
MODULE_PARM_DESC(now_khz, "what the PLLs run at");

/* --- cpufreq --- */

static int f62_init(struct cpufreq_policy *policy)
{
	struct cluster *c = cluster_of(policy->cpu);
	unsigned int level;
	int ret;

	if (!c)
		return -ENODEV;
	level = measured_level(c);	/* again: these cores may have been off */
	if (!level)
		return -EIO;
	guard(mutex)(&limit_lock);
	ret = freq_qos_add_request(&policy->constraints, &c->heat, FREQ_QOS_MAX, c->allowed);
	if (ret < 0)
		return ret;
	mutex_lock(&send_lock);
	c->cur = level;
	mutex_unlock(&send_lock);
	cpumask_copy(policy->cpus, &c->cpus);
	policy->driver_data = c;
	policy->freq_table = c->table;
	policy->cpuinfo.transition_latency = 2 * NSEC_PER_MSEC;
	policy->dvfs_possible_from_any_cpu = true;
	policy->suspend_freq = c->lv.init_khz;
	return 0;
}

static void f62_exit(struct cpufreq_policy *policy)
{
	struct cluster *c = policy->driver_data;

	guard(mutex)(&limit_lock);
	if (freq_qos_request_active(&c->heat))
		freq_qos_remove_request(&c->heat);
}

static unsigned int f62_get(unsigned int cpu)
{
	struct cluster *c = cluster_of(cpu);

	return c ? READ_ONCE(c->cur) : 0;
}

static int f62_target(struct cpufreq_policy *policy, unsigned int index)
{
	struct cluster *c = policy->driver_data;
	unsigned int khz = c->table[index].frequency;

	/* the table holds nothing else; looked at again all the same */
	if (khz < c->min || khz > c->max || zt_dvfs_index(&c->lv, khz) < 0)
		return -EINVAL;
	guard(mutex)(&send_lock);
	if (READ_ONCE(send))
		return ask(c, khz);
	c->cur = khz;
	return 0;
}

static struct cpufreq_driver f62_driver = {
	.name		= "f62",
	.init		= f62_init,
	.exit		= f62_exit,
	.verify		= cpufreq_generic_frequency_table_verify,
	.target_index	= f62_target,
	.get		= f62_get,
	.suspend	= cpufreq_generic_suspend,	/* before a restart as well */
};

/* --- the start --- */

static void __iomem *map_register(struct device *dev, struct device_node *np, const char *name)
{
	u32 a;

	if (of_property_read_u32(np, name, &a) || !a || (a & 3))
		return NULL;
	return devm_ioremap(dev, a, 4);
}

static int find_cluster(struct device *dev, unsigned int i, unsigned int fvsize)
{
	struct device_node *np __free(device_node) = of_get_child_by_name(dev->of_node, known[i].name);
	struct cluster *c = &f62->cl[i];
	int cpu, k, ret;

	c->name = known[i].name;
	c->domain = known[i].domain;
	c->min = known[i].min;
	c->max = known[i].max;
	if (!np)
		return dev_err_probe(dev, -EINVAL, "%s: not in the device tree\n", c->name);
	for (k = 0; ; k++) {
		struct device_node *cn __free(device_node) = of_parse_phandle(np, "cpus", k);

		if (!cn)
			break;
		cpu = of_cpu_node_to_id(cn);
		if (cpu < 0 || cluster_of(cpu))
			return dev_err_probe(dev, -EINVAL, "%s: wrong cores\n", c->name);
		cpumask_set_cpu(cpu, &c->cpus);
	}
	c->pll = map_register(dev, np, "ztos,pll");
	c->pll_mux = map_register(dev, np, "ztos,pll-mux");
	c->pll_alt = map_register(dev, np, "ztos,pll-alt");
	if (!k || !c->pll || !c->pll_mux != !c->pll_alt)
		return dev_err_probe(dev, -EINVAL, "%s: no cores or no PLL\n", c->name);

	ret = zt_dvfs_read(read_word, (void __force *)f62->fvmap, fvsize, c->domain, c->min, c->max, c->max, &c->lv);
	if (ret)
		return dev_err_probe(dev, -EINVAL, "%s: the firmware's table makes no sense (%d)\n", c->name, ret);
	if (zt_dvfs_index(&c->lv, c->lv.init_khz) < 0)
		return dev_err_probe(dev, -EINVAL, "%s: starts at %u kHz, outside of the limits\n", c->name, c->lv.init_khz);
	for (k = 0; k < c->lv.n; k++)
		c->table[k].frequency = c->lv.khz[k];
	c->table[k].frequency = CPUFREQ_TABLE_END;

	c->allowed = c->lv.init_khz;
	c->cur = measured_level(c);
	if (!c->cur)
		return dev_err_probe(dev, -EINVAL, "%s: the PLL is at %u kHz, which is not in the table\n", c->name, measure(c));
	dev_info(dev, "%s: %u speeds from %u to %u kHz, S-Boot's is %u, now %u\n", c->name, c->lv.n,
		 c->lv.khz[0], c->lv.khz[c->lv.n - 1], c->lv.init_khz, c->cur);
	return 0;
}

static int start(struct device *dev)
{
	struct device_node *apm = dev->parent ? dev->parent->of_node : NULL;
	struct device_node *sram __free(device_node) = of_parse_phandle(apm, "shmem", 0);
	struct resource res;
	unsigned int i;
	u32 off;
	int ret;

	if (of_property_read_u32(dev->of_node, "ztos,acpm-channel", &f62->chan) ||
	    of_property_read_u32(dev->of_node, "ztos,fvmap", &off) || (off & 3))
		return dev_err_probe(dev, -EINVAL, "no channel or no table in the device tree\n");
	if (!sram || of_address_to_resource(sram, 0, &res) || off >= resource_size(&res))
		return dev_err_probe(dev, -EINVAL, "the firmware's memory\n");
	f62->handle = devm_acpm_get_by_node(dev, apm);
	if (IS_ERR(f62->handle))
		return dev_err_probe(dev, PTR_ERR(f62->handle), "no way to the firmware\n");
	f62->fvmap = devm_ioremap(dev, res.start + off, resource_size(&res) - off);
	if (!f62->fvmap)
		return -ENOMEM;
	for (i = 0; i < CLUSTERS; i++) {
		ret = find_cluster(dev, i, resource_size(&res) - off);
		if (ret)
			return ret;
	}
	dev_info(dev, "%s\n", send ? "requests are sent" : "nothing is sent (send=0)");
	return cpufreq_register_driver(&f62_driver);
}

static void forget(void)
{
	mutex_lock(&limit_lock);
	f62 = NULL;
	mutex_unlock(&limit_lock);
	cancel_delayed_work_sync(&silence);
}

static int f62_probe(struct platform_device *pdev)
{
	int ret;

	guard(mutex)(&life_lock);
	if (f62)
		return -EBUSY;
	f62 = devm_kzalloc(&pdev->dev, sizeof(*f62), GFP_KERNEL);
	if (!f62)
		return -ENOMEM;
	f62->dev = &pdev->dev;
	ret = start(&pdev->dev);
	if (ret)
		forget();
	return ret;
}

/* Without this driver nothing slows the cores down when it gets warm: S-Boot's speeds again. */
static void leave(void)
{
	unsigned int i;

	guard(cpus_read_lock)();
	guard(mutex)(&send_lock);
	for (i = 0; READ_ONCE(send) && i < CLUSTERS; i++) {
		struct cluster *c = &f62->cl[i];

		if (cpumask_intersects(&c->cpus, cpu_online_mask) && !same(measure(c), c->lv.init_khz))
			ask(c, c->lv.init_khz);
	}
}

static void f62_remove(struct platform_device *pdev)
{
	guard(mutex)(&life_lock);
	cpufreq_unregister_driver(&f62_driver);
	leave();
	forget();
}

static const struct of_device_id f62_match[] = {
	{ .compatible = "ztos,f62-cpufreq" },
	{ }
};
MODULE_DEVICE_TABLE(of, f62_match);

static struct platform_driver f62_platform_driver = {
	.driver	= { .name = "f62-cpufreq", .of_match_table = f62_match },
	.probe	= f62_probe,
	.remove	= f62_remove,
};
module_platform_driver(f62_platform_driver);

MODULE_DESCRIPTION("Processor speed of the Galaxy F62, through its power firmware");
MODULE_LICENSE("GPL");
