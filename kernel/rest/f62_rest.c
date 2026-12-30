// SPDX-License-Identifier: GPL-2.0-only
/*
 * f62_rest: lets those parts of the Galaxy F62's chip (Exynos 9825) rest that have nothing to do.
 *
 * S-Boot leaves the whole chip switched on, and the settings with which its parts stop their
 * own clocks in idle moments as they are after a reset. Samsung's kernel changes both at its
 * start, and so does this driver:
 *   - settings, in groups: the values are Samsung's (pmucal_lpm_init, in LineageOS's kernel
 *     for this phone in cal-if/exynos9820/flexpmu_cal_system_exynos9820.h);
 *   - areas of the chip that have a power switch and no driver in this port: cameras (isp...,
 *     vra2), neural network (npu...), signal processors (dsp..., iva), video (mfc) and 2D
 *     graphics (g2d). The steps are those of Samsung's pmucal_local_disable(): the secure
 *     firmware stores who may use the area, then the switch, then a look at whether it is off.
 *
 * What is to rest is said by name, in the parameter `rest`: "buses,g2d" when the module is
 * loaded or later, and "-g2d" takes it back. A register in an area without power stops the
 * phone for good when it is touched. So each access here is preceded by a look at whether the
 * area has power, and no area is offered that something else in this port uses.
 */

#include <linux/arm-smccc.h>
#include <linux/delay.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/string.h>

#ifdef F62_REST_CHIP	/* tests/rest-chip.c */
#include F62_REST_CHIP
#endif

#define PMU		0x15860000
#define PMU_SIZE	0x4000
#define SECURE_AREA	0x82000410	/* SMC_CMD_PREAPRE_PD_ONOFF */
#define TZPC_GROUP	2		/* RUNTIME_PM_TZPC_GROUP */

/* an area comes before the one it depends on */
enum { NPU1, NPU0, DSPS, DSPM, VRA2, ISPLP, ISPHQ, ISPPRE, IVA, MFC, G2D, VTS, AUD, DPU, G3D, AREAS, ALWAYS = AREAS };

static const struct area {
	const char *name;
	u16 reg;		/* the switch in the PMU, bit 0; the state is in the next one */
	u8 needs;		/* another area */
	bool used;		/* by the drivers for the screen and the graphics chip */
	u32 secure;		/* need_smc in the phone's device tree */
} areas[AREAS] = {
	[NPU1]	 = { "npu1", 0x1d80, NPU0, false, 0x17a20204 },
	[NPU0]	 = { "npu0", 0x1d00, ALWAYS, false, 0x17920204 },
	[DSPS]	 = { "dsps", 0x1f00, DSPM, false, 0x17f20204 },
	[DSPM]	 = { "dspm", 0x1e80, ALWAYS, false, 0x17ca0204 },
	[VRA2]	 = { "vra2", 0x2b00, ISPLP, false, 0x17610204 },
	[ISPLP]	 = { "isplp", 0x2480, ALWAYS, false, 0x17410204 },
	[ISPHQ]	 = { "isphq", 0x2400, ALWAYS, false, 0x17710204 },
	[ISPPRE] = { "isppre", 0x2500, DPU, false, 0x17010204 },
	[IVA]	 = { "iva", 0x2580, ALWAYS, false, 0x18070204 },
	[MFC]	 = { "mfc", 0x2600, ALWAYS, false, 0x18820204 },
	[G2D]	 = { "g2d", 0x2300, ALWAYS, false, 0x18a10204 },
	[VTS]	 = { "vts", 0x2a80, ALWAYS, false, 0x15410204 },	/* listens for a spoken word */
	[AUD]	 = { "aud", 0x1900, ALWAYS, false, 0x18c62000 },	/* sound */
	[DPU]	 = { "dpu", 0x1e00, ALWAYS, true },
	[G3D]	 = { "g3d", 0x2100, ALWAYS, true },
};

struct setting {
	u32 at, mask, value;
	u8 area;
	bool done;
	u32 before;
};

/* the buses' parts stop their clocks: BUS_COMPONENT_DRCG_EN in each block's system registers */
static struct setting buses[] = {
	{ 0x15820104, ~0, ~0, ALWAYS },		/* APM */
	{ 0x18c10104, ~0, ~0, AUD },
	{ 0x1a220104, ~0, ~0, ALWAYS },		/* BUSC */
	{ 0x15c20104, ~0, ~0, ALWAYS },		/* CMGP */
	{ 0x1a020104, ~0, ~0, ALWAYS },		/* CORE */
	{ 0x1d100104, ~0, ~0, ALWAYS },		/* CPUCL2 */
	{ 0x1d000104, ~0, ~0, ALWAYS },		/* CPUCL0 */
	{ 0x19010104, ~0, ~0, DPU },
	{ 0x17c10104, ~0, ~0, DSPM },
	{ 0x17f10104, ~0, ~0, DSPS },
	{ 0x13020104, ~0, ~0, ALWAYS },		/* FSYS0 */
	{ 0x13c10104, ~0, ~0, ALWAYS },		/* FSYS1 */
	{ 0x18ae0104, ~0, ~0, G2D },
	{ 0x17720104, ~0, ~0, ISPHQ },
	{ 0x17420104, ~0, ~0, ISPLP },
	{ 0x17020104, ~0, ~0, ISPPRE },
	{ 0x18010104, ~0, ~0, IVA },
	{ 0x18810104, ~0, ~0, MFC },
	{ 0x1bc20104, ~0, 0x7fffffff, ALWAYS },	/* MIF0 */
	{ 0x1bd20104, ~0, ~0, ALWAYS },		/* MIF1 */
	{ 0x1be20104, ~0, ~0, ALWAYS },		/* MIF2 */
	{ 0x1bf20104, ~0, ~0, ALWAYS },		/* MIF3 */
	{ 0x17910104, ~0, ~0, NPU0 },
	{ 0x17910404, ~0, ~0, NPU0 },		/* NPUC_DRCG_EN */
	{ 0x17a10104, ~0, ~0, NPU1 },
	{ 0x10420104, ~0, ~0, ALWAYS },		/* PERIC0 */
	{ 0x10820104, ~0, ~0, ALWAYS },		/* PERIC1 */
	{ 0x10030104, ~0, ~0, ALWAYS },		/* PERIS */
	{ 0x17620104, ~0, ~0, VRA2 },
	{ 0x15510104, ~0, ~0, VTS },
};

/* and so do the memories inside of the blocks: MEMCLK, next to the above */
static struct setting memories[] = {
	{ 0x15820108, 1, 0, ALWAYS },		/* APM */
	{ 0x18c10108, 1, 0, AUD },
	{ 0x1a220108, 1, 0, ALWAYS },		/* BUSC */
	{ 0x1a020108, 1, 0, ALWAYS },		/* CORE */
	{ 0x1d000108, 1, 0, ALWAYS },		/* CPUCL0 */
	{ 0x19010108, 1, 0, DPU },
	{ 0x17c10108, 1, 0, DSPM },
	{ 0x17f10108, 1, 0, DSPS },
	{ 0x13c10108, 1, 0, ALWAYS },		/* FSYS1 */
	{ 0x17720108, 1, 0, ISPHQ },
	{ 0x17420108, 1, 0, ISPLP },
	{ 0x17020108, 1, 0, ISPPRE },
	{ 0x18010108, 1, 0, IVA },
	{ 0x18810108, 1, 0, MFC },
	{ 0x17910108, 1, 0, NPU0 },
	{ 0x17a10108, 1, 0, NPU1 },
	{ 0x10420108, 1, 0, ALWAYS },		/* PERIC0 */
	{ 0x10820108, 1, 0, ALWAYS },		/* PERIC1 */
	{ 0x10030108, 1, 0, ALWAYS },		/* PERIS */
	{ 0x17620108, 1, 0, VRA2 },
	{ 0x15510108, 1, 0, VTS },
};

/* the clock blocks: HCHGEN_CLKMUX, then QCH_CON of the cores' counters */
static struct setting clocks[] = {
	{ 0x1a240850, 1, 1, ALWAYS },		/* CMU */
	{ 0x1a030850, 1, 1, ALWAYS },		/* CORE */
	{ 0x1d020850, 0x7f, 1, ALWAYS },	/* CPUCL0 */
	{ 0x1d030840, 0x7f, 1, ALWAYS },	/* CPUCL1 */
	{ 0x1bc00850, 1, 1, ALWAYS },		/* MIF0 */
	{ 0x1bd00850, 1, 1, ALWAYS },		/* MIF1 */
	{ 0x1be00850, 1, 1, ALWAYS },		/* MIF2 */
	{ 0x1bf00850, 1, 1, ALWAYS },		/* MIF3 */
	{ 0x10020850, 0x1f, 0, ALWAYS },	/* PERIS */
	{ 0x18c00850, 0x1f, 1, AUD },
	{ 0x1d0230b4, 7, 6, ALWAYS },
	{ 0x1a0330b4, 7, 6, ALWAYS },
	{ 0x1a0330b8, 7, 6, ALWAYS },
	{ 0x1a0330bc, 7, 6, ALWAYS },
	{ 0x1a0330c0, 7, 6, ALWAYS },
	{ 0x1a0330e0, 7, 6, ALWAYS },
	{ 0x1a0330e4, 7, 6, ALWAYS },
	{ 0x1a0330e8, 7, 6, ALWAYS },
	{ 0x1a0330ec, 7, 6, ALWAYS },
};

/* the processor: CLKDIV2PH, then SHORTSTOP */
static struct setting cores[] = {
	{ 0x1d020840, 0x3fffff, 0x3ff000, ALWAYS },	/* CPUCL0 */
	{ 0x1d030830, 0x3fffff, 0x3ff181, ALWAYS },	/* CPUCL1 */
	{ 0x1d120838, 0x3fffff, 0x3ff181, ALWAYS },	/* CPUCL2 */
	{ 0x1d020834, ~0, 1, ALWAYS },			/* CPUCL0, for debugging */
	{ 0x1d030820, ~0, ~0, ALWAYS },			/* CPUCL1 */
	{ 0x1d020820, ~0, ~0, ALWAYS },			/* CPUCL0 */
	{ 0x1a030820, ~0, 1, ALWAYS },			/* CORE */
};

/* the display controller's channels: DYNAMIC_GATING_EN */
static struct setting display[] = {
	{ 0x19021a54, ~0, ~0, DPU }, { 0x19022a54, ~0, ~0, DPU }, { 0x19023a54, ~0, ~0, DPU },
	{ 0x19024a54, ~0, ~0, DPU }, { 0x19025a54, ~0, ~0, DPU }, { 0x19026a54, ~0, ~0, DPU },
	{ 0x19071058, ~0, ~0, DPU }, { 0x19072058, ~0, ~0, DPU }, { 0x19073058, ~0, ~0, DPU },
	{ 0x19074058, ~0, ~0, DPU }, { 0x19075058, ~0, ~0, DPU }, { 0x19076058, ~0, ~0, DPU },
	{ 0x19077354, ~0, ~0, DPU }, { 0x19060a54, ~0, ~0, DPU },
};

/* the graphics chip's clock block: CLKDIV2PH, SHORTSTOP; and its buses as above */
static struct setting graphics[] = {
	{ 0x18400824, 0x3fffff, 0x3ff181, G3D }, { 0x18400820, ~0, 1, G3D }, { 0x18420104, ~0, ~0, G3D },
};

static const struct group {
	const char *name;
	struct setting *set;
	unsigned int n;
} groups[] = {
	{ "buses", buses, ARRAY_SIZE(buses) }, { "memories", memories, ARRAY_SIZE(memories) },
	{ "clocks", clocks, ARRAY_SIZE(clocks) }, { "cores", cores, ARRAY_SIZE(cores) },
	{ "display", display, ARRAY_SIZE(display) }, { "graphics", graphics, ARRAY_SIZE(graphics) },
};

static DEFINE_MUTEX(lock);
static void __iomem *pmu;
static char first[256];		/* what was asked for when the module was loaded */

static bool has_power(unsigned int area)
{
	return area == ALWAYS || (readl(pmu + areas[area].reg + 4) & 1);
}

/* --- settings --- */

static int put(struct setting *s, bool rest)	/* 1: the register did not take it */
{
	void __iomem *p = ioremap(s->at, 4);
	u32 v;

	if (!p)
		return -ENOMEM;
	v = readl(p);
	if (rest)
		s->before = v;
	v = (v & ~s->mask) | ((rest ? s->value : s->before) & s->mask);
	writel(v, p);
	s->done = rest;
	v ^= readl(p);
	iounmap(p);
	return !!(v & s->mask);
}

static int settings(const struct group *g, bool rest, unsigned int area)	/* AREAS: for all of them */
{
	unsigned int i, n = 0, refused = 0;
	int ret;

	for (i = 0; i < g->n; i++) {
		struct setting *s = &g->set[i];

		if ((area != AREAS && s->area != area) || s->done == rest || !has_power(s->area))
			continue;
		ret = put(s, rest);
		if (ret < 0)
			return ret;
		n++;
		refused += ret;
	}
	if (area == AREAS || refused)
		pr_info("f62_rest: %s: %u settings %s%s\n", g->name, n, rest ? "as Samsung has them" : "as they were",
			refused ? ", but some were not taken" : "");
	return refused ? -EIO : 0;
}

/* --- areas --- */

static bool turned(const struct area *a, bool on)
{
	unsigned int i;

	writel((readl(pmu + a->reg) & ~1) | on, pmu + a->reg);
	for (i = 0; i < 1000; i++) {
		udelay(10);	/* before the first look too: it may not have begun yet */
		if ((readl(pmu + a->reg + 4) & 1) == on)
			return true;
	}
	return false;
}

static int secure(const struct area *a, bool on)	/* who may use it is stored, or put back */
{
	struct arm_smccc_res res;

	arm_smccc_smc(SECURE_AREA, on, a->secure, TZPC_GROUP, 0, 0, 0, 0, &res);
	return res.a0;
}

static int area_rests(unsigned int i, bool rest)
{
	const struct area *a = &areas[i];
	unsigned int k;
	int ret;

	if (a->used)
		return -EPERM;
	if (has_power(i) == !rest)
		return 0;
	if (rest) {
		for (k = 0; k < AREAS; k++)
			if (areas[k].needs == i && has_power(k))
				return -EBUSY;
		ret = secure(a, false);
		if (ret) {
			pr_err("f62_rest: %s: the secure firmware says no (%d)\n", a->name, ret);
			return -EACCES;
		}
		if (turned(a, false)) {
			for (k = 0; k < ARRAY_SIZE(groups); k++)	/* its settings are lost now */
				for (ret = 0; ret < groups[k].n; ret++)
					if (groups[k].set[ret].area == i)
						groups[k].set[ret].done = false;
			pr_info("f62_rest: %s is off\n", a->name);
			return 0;
		}
		pr_err("f62_rest: %s does not go off\n", a->name);
	} else if (!has_power(a->needs)) {
		return -EBUSY;
	}
	if (!turned(a, true)) {
		pr_err("f62_rest: %s does not come back\n", a->name);
		return -EIO;
	}
	ret = secure(a, true);
	pr_info("f62_rest: %s is on (%d)\n", a->name, ret);
	return rest || ret ? -EIO : 0;
}

/* --- by name --- */

static int one(const char *name)
{
	bool rest = *name != '-';
	unsigned int i;

	name += !rest;
	for (i = 0; i < ARRAY_SIZE(groups); i++)
		if (!strcmp(name, groups[i].name))
			return settings(&groups[i], rest, AREAS);
	for (i = 0; i < AREAS; i++)
		if (!strcmp(name, areas[i].name))
			return area_rests(i, rest);
	return -ENOENT;
}

static int each(char *names)	/* one that fails does not keep the others from it */
{
	int ret, worst = 0;
	char *name;

	while ((name = strsep(&names, ", \n"))) {
		if (!*name)
			continue;
		ret = one(name);
		if (ret) {
			pr_err("f62_rest: %s: not done (%d)\n", name, ret);
			worst = ret;
		}
	}
	return worst;
}

static int rest_set(const char *text, const struct kernel_param *kp)
{
	char names[sizeof(first)];

	if (strscpy(names, text) < 0)
		return -E2BIG;
	guard(mutex)(&lock);
	if (pmu)
		return each(names);
	memcpy(first, names, sizeof(first));	/* f62_init() does it */
	return 0;
}

static int rest_get(char *text, const struct kernel_param *kp)
{
	unsigned int i, k, n;
	int len = 0;

	guard(mutex)(&lock);
	if (!pmu)
		return -ENODEV;
	for (i = 0; i < ARRAY_SIZE(groups); i++) {
		for (k = n = 0; k < groups[i].n; k++)
			n += groups[i].set[k].done;
		len += sysfs_emit_at(text, len, "%s %u of %u\n", groups[i].name, n, groups[i].n);
	}
	for (i = 0; i < AREAS; i++)
		len += sysfs_emit_at(text, len, "%s %s\n", areas[i].name, has_power(i) ? "on" : "off");
	return len;
}

static const struct kernel_param_ops rest_ops = { .set = rest_set, .get = rest_get };
module_param_cb(rest, &rest_ops, NULL, 0644);
MODULE_PARM_DESC(rest, "names of settings and areas that are to rest, \"-name\" takes it back");

static int __init f62_init(void)
{
	if (!of_machine_is_compatible("samsung,f62"))
		return -ENODEV;
	guard(mutex)(&lock);
	pmu = ioremap(PMU, PMU_SIZE);
	if (!pmu)
		return -ENOMEM;
	each(first);	/* and says so if something was not done */
	return 0;
}
module_init(f62_init);

static void __exit f62_exit(void)	/* everything stays as it is */
{
	iounmap(pmu);
}
module_exit(f62_exit);

MODULE_DESCRIPTION("Lets unused parts of the Galaxy F62's chip rest");
MODULE_LICENSE("GPL");
