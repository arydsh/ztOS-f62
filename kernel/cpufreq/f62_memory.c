// SPDX-License-Identifier: GPL-2.0-only
/*
 * f62_memory: the speed of the Galaxy F62's memory and of its buses (Exynos 9825).
 *
 * S-Boot leaves the memory at 2093 MHz and the buses at 534 MHz, and without this driver
 * that is how they stay, whether there is anything to do or not. Samsung's kernel lowers
 * both whenever it can, by counting the traffic. This one goes by who is at work:
 *   - the processor: the faster its cores, the faster the memory. For the big ones Samsung
 *     demands a least speed with each of theirs (ECT, dvfs_cpucl2). The memory is there
 *     before the cores are, and slows down only after them;
 *   - the graphics chip and the storage, whose drivers say when they begin and when they
 *     are done (f62_memory_need), and a cable. For these two the speeds are Samsung's.
 * Faster is at once, slower after a tenth of a second in which nobody needed more.
 *
 * The rest is as in f62_cpufreq, next to this file:
 *   - the speeds are those in the table of the phone's own power firmware (APM). The table
 *     also has what each PLL, selector and divider is set to with each of them. So the
 *     driver can see which speed is there at its start, and if a request was carried out;
 *   - a request is one message, {domain, kHz, 0, 0}. The firmware picks the voltage and does
 *     all the rest. This driver writes to no register;
 *   - after five failed requests in a row, or many in between, it asks for nothing more;
 *   - before a restart it sets S-Boot's speeds;
 *   - nothing is sent unless the parameter `send` is 1. Without it the driver only acts as if.
 */

#include <linux/bitops.h>
#include <linux/cpufreq.h>
#include <linux/firmware/samsung/exynos-acpm-protocol.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/ktime.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/notifier.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/platform_device.h>
#include <linux/power_supply.h>
#include <linux/units.h>
#include <linux/workqueue.h>

#include "zt-dvfs-table.h"

enum { MEMORY, BUSES, DISPLAY, PARTS };

/*
 * All that may ever be asked for. The memory's 2094 MHz are its 2093 with a higher voltage,
 * and change a PLL that is not its own.
 */
static const struct {
	const char *name;
	unsigned int domain, min, max;	/* the firmware's number for it, kHz */
} known[PARTS] = {
	[MEMORY]  = { "memory", 0, 421000, 2093000 },
	[BUSES]   = { "buses", 1, 200000, 534000 },
	[DISPLAY] = { "display", 6, 333000, 534000 },
};

/* kHz: from this speed on, at least that much */
struct step { unsigned int from, least; };
static const struct step with_small[] = { { 1950000, 1794000 }, { 1742000, 1352000 }, { 1456000, 845000 }, {} };
static const struct step with_middle[] = { { 2210000, 2093000 }, { 1794000, 1539000 }, { 1508000, 1014000 }, { 1066000, 676000 }, {} };
/* never less than Samsung's: 1014000 from 1820000 on, 845000 from 1378000, 676000 from 1144000 */
static const struct step with_big[] = { { 2080000, 2093000 }, { 1820000, 1539000 }, { 1378000, 1014000 }, { 1144000, 845000 }, { 936000, 676000 }, {} };
static const struct step with_memory[] = { { 1539000, 534000 }, { 1014000, 400000 }, { 676000, 267000 }, {} };	/* the buses */

static const struct { unsigned int cpu; const struct step *steps; } groups[] = { { 0, with_small }, { 4, with_middle }, { 6, with_big } };
#define GROUPS		ARRAY_SIZE(groups)
#define NOT_KNOWN	1014000		/* the memory for cores nobody controls: S-Boot's speeds need less */

static const struct {
	const char *name;
	unsigned int memory, buses;	/* kHz, the least while it is at work */
} needs[] = {	/* f62_memory_need() has the first two by their number */
	{ "graphics", 1014000, 0 },
	{ "storage", 0, 534000 },	/* ufs-pm-qos-int */
	{ "cable", 0, 400000 },		/* usb-pm-qos-int */
};
enum { GRAPHICS, STORAGE, CABLE };

#define CLOCKS		0x1a240000	/* the central clock block, as the table has it. It always has power */
#define CLOCKS_SIZE	0x8000
#define PLL_ON		BIT(31)
#define PLL_RATE	0x03ff3f07
#define SETTING		0x000100ff	/* of a selector or a divider, and that it is not just changing */
#define MEMBERS		16
#define WAIT		msecs_to_jiffies(100)
#define FAILED		5		/* a failed request weighs as much as five good ones */
#define GIVE_UP		(5 * FAILED)

struct part {
	struct zt_dvfs_levels lv;
	struct { void __iomem *reg; u32 mask, want[ZT_DVFS_MAX_LV]; } member[MEMBERS];
	unsigned int members, start, cur;	/* the last two: levels, S-Boot's and the present one */
	unsigned int peak;			/* the highest that was needed since slow_down() */
	ktime_t since;
	u64 spent[ZT_DVFS_MAX_LV];		/* ns at each level */
};

struct f62_memory {
	struct device *dev;
	struct acpm_handle *handle;
	u32 chan;
	void __iomem *table, *clocks;
	unsigned int size;		/* the table's */
	struct part part[PARTS];
	unsigned int cores[GROUPS];	/* kHz they run at, or will in a moment. 0: not known */
	unsigned long at_work;		/* bits, as in `needs` */
	bool leaving;
};

static struct f62_memory *d;		/* one phone, one memory */
static DEFINE_MUTEX(lock);		/* for all of this; nothing is allocated under it: the storage waits for it */
static unsigned int trouble;		/* FAILED more with each failure, 1 less with each success */

static bool send;
static bool stopped;
module_param(stopped, bool, 0444);
MODULE_PARM_DESC(stopped, "too many requests failed, nothing is sent any more (send = 0, then 1, tries again)");
static unsigned int slowest_us;
module_param(slowest_us, uint, 0444);
MODULE_PARM_DESC(slowest_us, "the longest a good request took, until the clocks had followed");
static unsigned int changes;
module_param(changes, uint, 0444);
MODULE_PARM_DESC(changes, "how often a speed changed");
static unsigned int least[PARTS] = { 421000, 200000, 534000 };

/* --- the firmware's table --- */

static unsigned int read_word(void *ctx, unsigned int off)
{
	return readl((void __iomem *)ctx + off);
}

static u32 word(const struct f62_memory *m, unsigned int off)
{
	return off <= m->size - 4 ? readl(m->table + (off & ~3)) : 0;
}

static u16 half(const struct f62_memory *m, unsigned int off)
{
	return word(m, off) >> 8 * (off & 2);
}

static u8 byte(const struct f62_memory *m, unsigned int off)
{
	return word(m, off) >> 8 * (off & 3);
}

/*
 * The registers in the central clock block that belong to this part, with what they are set to
 * at each level. In the table there is a list of registers, the PLLs first, and for each
 * level a row of bytes, one for each register: its setting, or for a PLL the number of one of
 * the rates that stand with it.
 */
static int read_members(struct f62_memory *m, unsigned int i)
{
	struct part *p = &m->part[i];
	unsigned int h = ZT_DVFS_FVMAP_HDR * known[i].domain, n = byte(m, h + 2), plls = byte(m, h + 3);
	unsigned int list = half(m, h + 18), speeds = half(m, h + 20), rows = half(m, h + 22), top, k, l, o;

	if (!n || n > MEMBERS || plls > n || list + 2 * n > m->size || rows + n * p->lv.n_fw > m->size)
		return -EINVAL;
	for (top = 0; word(m, speeds + 8 * top) != p->lv.khz[p->lv.n - 1]; top++)	/* its highest level comes first */
		;
	for (k = 0; k < n; k++) {
		bool pll = k < plls;
		u32 a;

		o = half(m, list + 2 * k);
		a = pll ? word(m, o) : half(m, h + 12 + 2 * (o & 3)) << 16 | (o & ~3);
		a = (a & 0x0fffffff) | 0x10000000;	/* the firmware sees the registers at another place */
		if ((a & 3) || a < CLOCKS || a >= CLOCKS + CLOCKS_SIZE)
			continue;
		p->member[p->members].reg = m->clocks + (a - CLOCKS);
		p->member[p->members].mask = pll ? PLL_ON | PLL_RATE : SETTING;
		for (l = 0; l < p->lv.n; l++) {
			u32 v = byte(m, rows + n * (top + p->lv.n - 1 - l) + k);

			if (pll) {
				v = v < half(m, o + 6) ? word(m, o + 8 + 4 * v) & PLL_RATE : 0;
				if (!v)
					return -EINVAL;
				v |= PLL_ON;
			}
			p->member[p->members].want[l] = v;
		}
		p->members++;
	}
	for (k = 0; k < p->lv.n; k++)	/* no two of them may look the same */
		for (l = 0; l < k; l++) {
			for (o = 0; o < p->members && p->member[o].want[k] == p->member[o].want[l]; o++)
				;
			if (o == p->members)
				return -EINVAL;
		}
	return 0;
}

static bool fits(const struct part *p, unsigned int level)
{
	unsigned int k;

	for (k = 0; k < p->members; k++)
		if ((readl(p->member[k].reg) & p->member[k].mask) != p->member[k].want[level])
			return false;
	return true;
}

static int level_now(const struct part *p)	/* -1: none of them */
{
	int l = p->lv.n;

	while (--l >= 0 && !fits(p, l))
		;
	return l;
}

static unsigned int level_for(const struct part *p, unsigned int khz)	/* the slowest that is fast enough */
{
	unsigned int l = 0;

	while (l < p->lv.n - 1 && p->lv.khz[l] < khz)
		l++;
	return l;
}

/* --- the requests; all of it under the lock --- */

static void is_at(struct part *p, unsigned int level)
{
	ktime_t now = ktime_get();

	p->spent[p->cur] += ktime_to_ns(ktime_sub(now, p->since));
	p->since = now;
	changes += p->cur != level;
	p->cur = level;
}

/* one request to the firmware, then a look at the clocks */
static void ask(unsigned int i, unsigned int level)
{
	struct part *p = &d->part[i];
	unsigned int khz = p->lv.khz[level];
	ktime_t begin = ktime_get();
	bool there = false;
	int ret, got;

	if (level == p->cur || stopped)
		return;
	if (!send) {
		is_at(p, level);
		return;
	}
	ret = d->handle->ops->dvfs.set_rate(d->handle, d->chan, known[i].domain, (unsigned long)khz * HZ_PER_KHZ);
	if (!ret && !read_poll_timeout(fits, there, there, 50, 10000, false, p, level)) {
		is_at(p, level);
		slowest_us = max(slowest_us, (unsigned int)ktime_us_delta(ktime_get(), begin));
		if (trouble)
			trouble--;
		return;
	}
	got = level_now(p);
	if (got >= 0)
		is_at(p, got);
	dev_err(d->dev, "%s: asked for %u kHz (%d), it is at %u kHz\n", known[i].name, khz, ret, got < 0 ? 0 : p->lv.khz[got]);
	trouble += FAILED;
	if (trouble >= GIVE_UP) {
		stopped = true;
		dev_err(d->dev, "too many failed requests: nothing more is asked for\n");
	}
}

static void back(void)	/* to S-Boot's speeds */
{
	unsigned int i = PARTS;

	while (i--)
		ask(i, d->part[i].start);
}

static unsigned int step(const struct step *s, unsigned int khz)
{
	while (s->from && khz < s->from)
		s++;
	return s->least;
}

static void slow_down(struct work_struct *work);
static DECLARE_DELAYED_WORK(slower, slow_down);

/* What does everybody need together? If that is more than there is, it is asked for right now. */
static void settle(void)
{
	unsigned int khz[PARTS], i;
	bool again = false;

	if (!d || d->leaving)
		return;
	memcpy(khz, least, sizeof(khz));
	for (i = 0; i < GROUPS; i++)
		khz[MEMORY] = max(khz[MEMORY], d->cores[i] ? step(groups[i].steps, d->cores[i]) : NOT_KNOWN);
	for_each_set_bit(i, &d->at_work, ARRAY_SIZE(needs)) {
		khz[MEMORY] = max(khz[MEMORY], needs[i].memory);
		khz[BUSES] = max(khz[BUSES], needs[i].buses);
	}
	khz[BUSES] = max(khz[BUSES], step(with_memory, khz[MEMORY]));
	for (i = PARTS; i--; ) {	/* the buses before the memory */
		struct part *p = &d->part[i];
		unsigned int level = level_for(p, khz[i]);

		p->peak = max(p->peak, level);
		if (level > p->cur)
			ask(i, level);
		again |= p->cur != level;
	}
	if (again && !stopped)	/* it may be waiting already */
		queue_delayed_work(system_highpri_wq, &slower, WAIT);
}

static void slow_down(struct work_struct *work)
{
	unsigned int i;

	guard(mutex)(&lock);
	if (!d || d->leaving)
		return;
	for (i = 0; i < PARTS; i++) {	/* the memory before the buses */
		struct part *p = &d->part[i];

		if (p->peak < p->cur)
			ask(i, p->peak);
		p->peak = 0;
	}
	settle();
}

/* --- who is at work --- */

static unsigned int group_of(const struct cpufreq_policy *policy)
{
	return policy->cpu >= groups[2].cpu ? 2 : policy->cpu >= groups[1].cpu;
}

static int cores_change(struct notifier_block *nb, unsigned long what, void *data)
{
	const struct cpufreq_freqs *f = data;
	unsigned int i = group_of(f->policy);

	guard(mutex)(&lock);
	if (d && (what == CPUFREQ_POSTCHANGE || f->new > d->cores[i])) {
		d->cores[i] = f->new;
		settle();
	}
	return NOTIFY_OK;
}

static int control_changes(struct notifier_block *nb, unsigned long what, void *data)
{
	const struct cpufreq_policy *policy = data;

	guard(mutex)(&lock);
	if (d) {
		d->cores[group_of(policy)] = what == CPUFREQ_CREATE_POLICY ? policy->cur : 0;
		settle();
	}
	return NOTIFY_OK;
}

void f62_memory_need(unsigned int who, bool at_work);	/* no header has it: it is looked up by name */

/**
 * f62_memory_need - the graphics chip or the storage begins, or is done
 * @who: 0 the graphics chip, 1 the storage
 * @at_work: when it begins, the speed it needs is there on return
 *
 * May sleep. The two drivers find it with __symbol_get(), so they work without this one too.
 */
void f62_memory_need(unsigned int who, bool at_work)
{
	guard(mutex)(&lock);
	if (d && who < ARRAY_SIZE(needs) && at_work != test_bit(who, &d->at_work)) {
		__assign_bit(who, &d->at_work, at_work);
		settle();
	}
}
EXPORT_SYMBOL_GPL(f62_memory_need);

static void look_for_cable(struct work_struct *work)
{
	f62_memory_need(CABLE, power_supply_is_system_supplied() > 0);
}
static DECLARE_WORK(cable, look_for_cable);

static int supply_changes(struct notifier_block *nb, unsigned long what, void *data)
{
	schedule_work(&cable);
	return NOTIFY_OK;
}

static struct notifier_block cores_nb = { .notifier_call = cores_change };
static struct notifier_block control_nb = { .notifier_call = control_changes };
static struct notifier_block supply_nb = { .notifier_call = supply_changes };

/* --- the parameters --- */

static int send_set(const char *text, const struct kernel_param *kp)
{
	unsigned int i;
	bool on;
	int ret = kstrtobool(text, &on);

	if (ret)
		return ret;
	guard(mutex)(&lock);
	if (d && send && !on)
		back();
	if (d && !send && on) {
		trouble = 0;
		stopped = false;
		for (i = 0; i < PARTS; i++) {	/* until now that was only as if */
			ret = level_now(&d->part[i]);
			if (ret < 0)
				return -EIO;
			is_at(&d->part[i], ret);
		}
	}
	send = on;
	settle();
	return 0;
}

static const struct kernel_param_ops send_ops = { .set = send_set, .get = param_get_bool };
module_param_cb(send, &send_ops, &send, 0644);
MODULE_PARM_DESC(send, "1: send the requests to the power firmware (0: S-Boot's speeds, and only act as if)");

static int least_set(const char *text, const struct kernel_param *kp)
{
	unsigned int khz[PARTS], i;
	char more;

	BUILD_BUG_ON(PARTS != 3);
	if (sscanf(text, "%u,%u,%u %c", &khz[0], &khz[1], &khz[2], &more) != 3)
		return -EINVAL;
	guard(mutex)(&lock);
	for (i = 0; i < PARTS; i++)
		least[i] = clamp(khz[i], known[i].min, known[i].max);
	settle();
	return 0;
}

static int least_get(char *text, const struct kernel_param *kp)
{
	return sysfs_emit(text, "%u,%u,%u\n", least[0], least[1], least[2]);
}

static const struct kernel_param_ops least_ops = { .set = least_set, .get = least_get };
module_param_cb(least, &least_ops, NULL, 0644);
MODULE_PARM_DESC(least, "kHz the memory, the buses and the display's clock run at when nobody needs more");

static int need_set(const char *text, const struct kernel_param *kp)
{
	unsigned int i, on;
	char name[12], more;

	if (sscanf(text, "%11s %u %c", name, &on, &more) != 2 || on > 1)
		return -EINVAL;
	for (i = 0; i < ARRAY_SIZE(needs); i++)
		if (!strcmp(name, needs[i].name)) {
			f62_memory_need(i, on);
			return 0;
		}
	return -EINVAL;
}

static int need_get(char *text, const struct kernel_param *kp)
{
	unsigned int i;
	int n;

	guard(mutex)(&lock);
	if (!d)
		return -ENODEV;
	n = sysfs_emit(text, "cores %u %u %u", d->cores[0], d->cores[1], d->cores[2]);
	for (i = 0; i < ARRAY_SIZE(needs); i++)
		n += sysfs_emit_at(text, n, ", %s %d", needs[i].name, test_bit(i, &d->at_work));
	return n + sysfs_emit_at(text, n, "\n");
}

static const struct kernel_param_ops need_ops = { .set = need_set, .get = need_get };
module_param_cb(need, &need_ops, NULL, 0644);
MODULE_PARM_DESC(need, "who is at work; to try something out, \"graphics 1\" pretends it is");

static int now_get(char *text, const struct kernel_param *kp)
{
	unsigned int i;
	int n = 0;

	guard(mutex)(&lock);
	if (!d)
		return -ENODEV;
	for (i = 0; i < PARTS; i++) {
		int l = level_now(&d->part[i]);

		n += sysfs_emit_at(text, n, "%u%c", l < 0 ? 0 : d->part[i].lv.khz[l], i < PARTS - 1 ? ' ' : '\n');
	}
	return n;
}

static const struct kernel_param_ops now_ops = { .get = now_get };
module_param_cb(now_khz, &now_ops, NULL, 0444);
MODULE_PARM_DESC(now_khz, "what the clocks of the memory, the buses and the display say");

static int spent_get(char *text, const struct kernel_param *kp)
{
	unsigned int i, l;
	int n = 0;

	guard(mutex)(&lock);
	if (!d)
		return -ENODEV;
	for (i = 0; i < PARTS; i++) {
		struct part *p = &d->part[i];

		is_at(p, p->cur);
		n += sysfs_emit_at(text, n, "%s", known[i].name);
		for (l = 0; l < p->lv.n; l++)
			n += sysfs_emit_at(text, n, " %u=%llu", p->lv.khz[l], div_u64(p->spent[l], NSEC_PER_MSEC));
		n += sysfs_emit_at(text, n, "\n");
	}
	return n;
}

static const struct kernel_param_ops spent_ops = { .get = spent_get };
module_param_cb(spent, &spent_ops, NULL, 0444);
MODULE_PARM_DESC(spent, "ms at each speed");

/* --- the start --- */

static int read_part(struct f62_memory *m, unsigned int i)
{
	struct part *p = &m->part[i];
	int ret = zt_dvfs_read(read_word, (void __force *)m->table, m->size, known[i].domain, known[i].min, known[i].max, known[i].max, &p->lv);

	if (!ret)
		ret = read_members(m, i);
	if (ret)
		return dev_err_probe(m->dev, -EINVAL, "%s: the firmware's table makes no sense (%d)\n", known[i].name, ret);
	ret = zt_dvfs_index(&p->lv, p->lv.init_khz);
	if (ret < 0)
		return dev_err_probe(m->dev, -EINVAL, "%s: starts at %u kHz, outside of the limits\n", known[i].name, p->lv.init_khz);
	p->start = ret;
	ret = level_now(p);
	if (ret < 0)
		return dev_err_probe(m->dev, -EINVAL, "%s: the clocks fit none of its speeds\n", known[i].name);
	p->cur = ret;
	p->since = ktime_get();
	dev_info(m->dev, "%s: %u speeds from %u to %u kHz, told by %u clocks; S-Boot's is %u, now %u\n", known[i].name, p->lv.n,
		 p->lv.khz[0], p->lv.khz[p->lv.n - 1], p->members, p->lv.init_khz, p->lv.khz[p->cur]);
	return 0;
}

static int start(struct f62_memory *m)
{
	struct device_node *apm = m->dev->parent ? m->dev->parent->of_node : NULL;
	struct device_node *sram __free(device_node) = of_parse_phandle(apm, "shmem", 0);
	struct resource res;
	u32 off, clocks;
	unsigned int i;
	int ret;

	if (of_property_read_u32(m->dev->of_node, "ztos,acpm-channel", &m->chan) || of_property_read_u32(m->dev->of_node, "ztos,fvmap", &off) ||
	    of_property_read_u32(m->dev->of_node, "ztos,clocks", &clocks) || (off & 3) || !clocks)
		return dev_err_probe(m->dev, -EINVAL, "no channel, table or clocks in the device tree\n");
	if (!sram || of_address_to_resource(sram, 0, &res) || off >= resource_size(&res))
		return dev_err_probe(m->dev, -EINVAL, "the firmware's memory\n");
	m->handle = devm_acpm_get_by_node(m->dev, apm);
	if (IS_ERR(m->handle))
		return dev_err_probe(m->dev, PTR_ERR(m->handle), "no way to the firmware\n");
	m->size = resource_size(&res) - off;
	m->table = devm_ioremap(m->dev, res.start + off, m->size);
	m->clocks = devm_ioremap(m->dev, clocks, CLOCKS_SIZE);
	if (!m->table || !m->clocks)
		return -ENOMEM;
	for (i = 0; i < PARTS; i++) {
		ret = read_part(m, i);
		if (ret)
			return ret;
	}
	return 0;
}

static int f62_probe(struct platform_device *pdev)
{
	struct f62_memory *m = devm_kzalloc(&pdev->dev, sizeof(*m), GFP_KERNEL);
	unsigned int i;
	int ret;

	if (!m)
		return -ENOMEM;
	m->dev = &pdev->dev;
	ret = start(m);
	if (ret)
		return ret;
	ret = cpufreq_register_notifier(&cores_nb, CPUFREQ_TRANSITION_NOTIFIER);
	if (ret)
		return dev_err_probe(m->dev, ret, "nobody would tell how fast the cores are\n");
	cpufreq_register_notifier(&control_nb, CPUFREQ_POLICY_NOTIFIER);
	power_supply_reg_notifier(&supply_nb);
	dev_info(m->dev, "%s\n", send ? "requests are sent" : "nothing is sent (send=0)");
	/* until its driver says that it sleeps, and until we have looked */
	m->at_work = BIT(STORAGE) | BIT(CABLE);
	scoped_guard(mutex, &lock) {	/* cores that change right now are told of once more when they have */
		d = m;
		for (i = 0; i < GROUPS; i++)
			d->cores[i] = cpufreq_quick_get(groups[i].cpu);
		settle();
	}
	schedule_work(&cable);
	return 0;
}

/* before a restart as well: nobody knows whether S-Boot could start from anything else */
static void f62_shutdown(struct platform_device *pdev)
{
	guard(mutex)(&lock);
	if (d && !d->leaving) {
		back();
		d->leaving = true;
	}
}

static void f62_remove(struct platform_device *pdev)
{
	power_supply_unreg_notifier(&supply_nb);
	cpufreq_unregister_notifier(&control_nb, CPUFREQ_POLICY_NOTIFIER);
	cpufreq_unregister_notifier(&cores_nb, CPUFREQ_TRANSITION_NOTIFIER);
	cancel_work_sync(&cable);
	f62_shutdown(pdev);
	cancel_delayed_work_sync(&slower);
	guard(mutex)(&lock);
	d = NULL;
}

static const struct of_device_id f62_match[] = {
	{ .compatible = "ztos,f62-memory" },
	{ }
};
MODULE_DEVICE_TABLE(of, f62_match);

static struct platform_driver f62_driver = {
	.driver		= { .name = "f62-memory", .of_match_table = f62_match },
	.probe		= f62_probe,
	.remove		= f62_remove,
	.shutdown	= f62_shutdown,
};
module_platform_driver(f62_driver);

MODULE_DESCRIPTION("Speed of the Galaxy F62's memory and buses, through its power firmware");
MODULE_LICENSE("GPL");
