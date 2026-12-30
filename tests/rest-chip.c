// SPDX-License-Identifier: GPL-2.0-only
/*
 * Stands in for the parts of the Galaxy F62's chip that f62_rest switches off or gives other
 * settings, and for the secure firmware it asks. For the tests only (run-emulator.py --memory
 * and test-system.py): it is compiled into the driver, whose reads and writes come here.
 *
 * What would stop the phone, and what Samsung's kernel never does, is counted in `bad`. The
 * list of registers was made from Samsung's sources by a program and not from the driver, so
 * a wrong digit in one of the two shows. What is in them before is what was read on the phone.
 */

struct chip_register { u32 at, mask, wanted; u16 area; u32 before; };
static const struct chip_register chip_list[] = {	/* area: its place in the PMU, 0: always has power */
	{ 0x1a240850, 0x00000001, 0x00000001, 0x0000, 0x00000001 },	/* CMU_HCHGEN_CLKMUX */
	{ 0x1a030850, 0x00000001, 0x00000001, 0x0000, 0x00000001 },	/* CORE_HCHGEN_CLKMUX */
	{ 0x1d020850, 0x0000007f, 0x00000001, 0x0000, 0x00000001 },	/* CPUCL0_HCHGEN_CLKMUX */
	{ 0x1d020840, 0x003fffff, 0x003ff000, 0x0000, 0x00000000 },	/* CPUCL0_CLKDIV2PH */
	{ 0x1d030840, 0x0000007f, 0x00000001, 0x0000, 0x00000001 },	/* CPUCL1_HCHGEN_CLKMUX */
	{ 0x1d030830, 0x003fffff, 0x003ff181, 0x0000, 0x00000000 },	/* CPUCL1_CLKDIV2PH */
	{ 0x1d120838, 0x003fffff, 0x003ff181, 0x0000, 0x003ff181 },	/* CPUCL2_CTRL_EXT_EVENT */
	{ 0x18400824, 0x003fffff, 0x003ff181, 0x2100, 0x00000e7e },	/* G3D_CLKDIV2PH */
	{ 0x1bc00850, 0x00000001, 0x00000001, 0x0000, 0x00000001 },	/* MIF0_HCHGEN_CLKMUX */
	{ 0x1bd00850, 0x00000001, 0x00000001, 0x0000, 0x00000001 },	/* MIF1_HCHGEN_CLKMUX */
	{ 0x1be00850, 0x00000001, 0x00000001, 0x0000, 0x00000001 },	/* MIF2_HCHGEN_CLKMUX */
	{ 0x1bf00850, 0x00000001, 0x00000001, 0x0000, 0x00000001 },	/* MIF3_HCHGEN_CLKMUX */
	{ 0x10020850, 0x0000001f, 0x00000000, 0x0000, 0x00000001 },	/* PERIS_HCHGEN_CLKMUX */
	{ 0x18c00850, 0x0000001f, 0x00000001, 0x1900, 0x00000001 },	/* AUD_HCHGEN_CLKMUX */
	{ 0x18400820, 0xffffffff, 0x00000001, 0x2100, 0xfffffffe },	/* G3D_SHORTSTOP */
	{ 0x1d020834, 0xffffffff, 0x00000001, 0x0000, 0x00000001 },	/* CPUCL0_SHORTSTOP_DBG */
	{ 0x1d030820, 0xffffffff, 0xffffffff, 0x0000, 0x0000fff1 },	/* CPUCL1_SHORTSTOP */
	{ 0x1d020820, 0xffffffff, 0xffffffff, 0x0000, 0x0000fff1 },	/* CPUCL0_SHORTSTOP */
	{ 0x1a030820, 0xffffffff, 0x00000001, 0x0000, 0x00004111 },	/* CORE_SHORTSTOP */
	{ 0x15820104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_APM_BUS_COMPONENT_DRCG_EN */
	{ 0x18c10104, 0xffffffff, 0xffffffff, 0x1900, 0x00000000 },	/* SYSREG_AUD_BUS_COMPONENT_DRCG_EN */
	{ 0x1a220104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_BUSC_BUS_COMPONENT_DRCG_EN */
	{ 0x15c20104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_CMGP_BUS_COMPONENT_DRCG_EN */
	{ 0x1a020104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_CORE_BUS_COMPONENT_DRCG_EN */
	{ 0x1d100104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_CPUCL2_BUS_COMPONENT_DRCG_EN */
	{ 0x1d000104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_CPUCL0_BUS_COMPONENT_DRCG_EN */
	{ 0x19010104, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* SYSREG_DPU_BUS_COMPONENT_DRCG_EN */
	{ 0x17c10104, 0xffffffff, 0xffffffff, 0x1e80, 0x00000000 },	/* SYSREG_DSPM_BUS_COMPONENT_DRCG_EN */
	{ 0x17f10104, 0xffffffff, 0xffffffff, 0x1f00, 0x00000000 },	/* SYSREG_DSPS_BUS_COMPONENT_DRCG_EN */
	{ 0x13020104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_FSYS0_BUS_COMPONENT_DRCG_EN */
	{ 0x13c10104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_FSYS1_BUS_COMPONENT_DRCG_EN */
	{ 0x18ae0104, 0xffffffff, 0xffffffff, 0x2300, 0x00000000 },	/* SYSREG_G2D_BUS_COMPONENT_DRCG_EN */
	{ 0x18420104, 0xffffffff, 0xffffffff, 0x2100, 0x00000000 },	/* SYSREG_G3D_BUS_COMPONENT_DRCG_EN */
	{ 0x17720104, 0xffffffff, 0xffffffff, 0x2400, 0x00000000 },	/* SYSREG_ISPHQ_BUS_COMPONENT_DRCG_EN */
	{ 0x17420104, 0xffffffff, 0xffffffff, 0x2480, 0x00000000 },	/* SYSREG_ISPLP_BUS_COMPONENT_DRCG_EN */
	{ 0x17020104, 0xffffffff, 0xffffffff, 0x2500, 0x00000000 },	/* SYSREG_ISPPRE_BUS_COMPONENT_DRCG_EN */
	{ 0x18010104, 0xffffffff, 0xffffffff, 0x2580, 0x00000000 },	/* SYSREG_IVA_BUS_COMPONENT_DRCG_EN */
	{ 0x18810104, 0xffffffff, 0xffffffff, 0x2600, 0x00000000 },	/* SYSREG_MFC_BUS_COMPONENT_DRCG_EN */
	{ 0x1bc20104, 0xffffffff, 0x7fffffff, 0x0000, 0x00000000 },	/* SYSREG_MIF0_BUS_COMPONENT_DRCG_EN */
	{ 0x1bd20104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_MIF1_BUS_COMPONENT_DRCG_EN */
	{ 0x1be20104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_MIF2_BUS_COMPONENT_DRCG_EN */
	{ 0x1bf20104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_MIF3_BUS_COMPONENT_DRCG_EN */
	{ 0x17910104, 0xffffffff, 0xffffffff, 0x1d00, 0x00000000 },	/* SYSREG_NPU0_BUS_COMPONENT_DRCG_EN */
	{ 0x17910404, 0xffffffff, 0xffffffff, 0x1d00, 0x00000000 },	/* SYSREG_NPU0_NPUC_DRCG_EN */
	{ 0x17a10104, 0xffffffff, 0xffffffff, 0x1d80, 0x00000000 },	/* SYSREG_NPU1_BUS_COMPONENT_DRCG_EN */
	{ 0x10420104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_PERIC0_BUS_COMPONENT_DRCG_EN */
	{ 0x10820104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_PERIC1_BUS_COMPONENT_DRCG_EN */
	{ 0x10030104, 0xffffffff, 0xffffffff, 0x0000, 0x00000000 },	/* SYSREG_PERIS_BUS_COMPONENT_DRCG_EN */
	{ 0x17620104, 0xffffffff, 0xffffffff, 0x2b00, 0x00000000 },	/* SYSREG_VRA2_BUS_COMPONENT_DRCG_EN */
	{ 0x15510104, 0xffffffff, 0xffffffff, 0x2a80, 0x00000000 },	/* SYSREG_VTS_BUS_COMPONENT_DRCG_EN */
	{ 0x19021a54, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPP_DPP_GF0_DYNAMIC_GATING_EN */
	{ 0x19022a54, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPP_DPP_GF1_DYNAMIC_GATING_EN */
	{ 0x19023a54, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPP_DPP_VG_DYNAMIC_GATING_EN */
	{ 0x19024a54, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPP_DPP_VGF_DYNAMIC_GATING_EN */
	{ 0x19025a54, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPP_DPP_VGS_DYNAMIC_GATING_EN */
	{ 0x19026a54, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPP_DPP_VGRFS_DYNAMIC_GATING_EN */
	{ 0x19071058, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_DMA_IDMA_GF0_DYNAMIC_GATING_EN */
	{ 0x19072058, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_DMA_IDMA_GF1_DYNAMIC_GATING_EN */
	{ 0x19073058, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_DMA_IDMA_VG_DYNAMIC_GATING_EN */
	{ 0x19074058, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_DMA_IDMA_VGS_DYNAMIC_GATING_EN */
	{ 0x19075058, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_DMA_IDMA_VGF_DYNAMIC_GATING_EN */
	{ 0x19076058, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_DMA_IDMA_VGRFS_DYNAMIC_GATING_EN */
	{ 0x19077354, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_DMA_ODMA_WB_DYNAMIC_GATING_EN */
	{ 0x19060a54, 0xffffffff, 0xffffffff, 0x1e00, 0x00000000 },	/* DPU_DPU_WB_MUX_DPU_WB_DYNAMIC_GATING_EN */
	{ 0x15820108, 0x00000001, 0x00000000, 0x0000, 0x00000001 },	/* SYSREG_APM_MEMCLK */
	{ 0x18c10108, 0x00000001, 0x00000000, 0x1900, 0x00000001 },	/* SYSREG_AUD_MEMCLK */
	{ 0x1a220108, 0x00000001, 0x00000000, 0x0000, 0x00000000 },	/* SYSREG_BUSC_MEMCLK */
	{ 0x1a020108, 0x00000001, 0x00000000, 0x0000, 0x00000001 },	/* SYSREG_CORE_MEMCLK */
	{ 0x1d000108, 0x00000001, 0x00000000, 0x0000, 0x00000000 },	/* SYSREG_CPUCL0_MEMCLK */
	{ 0x19010108, 0x00000001, 0x00000000, 0x1e00, 0x00000001 },	/* SYSREG_DPU_MEMCLK */
	{ 0x17c10108, 0x00000001, 0x00000000, 0x1e80, 0x00000001 },	/* SYSREG_DSPM_MEMCLK */
	{ 0x17f10108, 0x00000001, 0x00000000, 0x1f00, 0x00000001 },	/* SYSREG_DSPS_MEMCLK */
	{ 0x13c10108, 0x00000001, 0x00000000, 0x0000, 0x00000001 },	/* SYSREG_FSYS1_MEMCLK */
	{ 0x17720108, 0x00000001, 0x00000000, 0x2400, 0x00000001 },	/* SYSREG_ISPHQ_MEMCLK */
	{ 0x17420108, 0x00000001, 0x00000000, 0x2480, 0x00000001 },	/* SYSREG_ISPLP_MEMCLK */
	{ 0x17020108, 0x00000001, 0x00000000, 0x2500, 0x00000001 },	/* SYSREG_ISPPRE_MEMCLK */
	{ 0x18010108, 0x00000001, 0x00000000, 0x2580, 0x00000001 },	/* SYSREG_IVA_MEMCLK */
	{ 0x18810108, 0x00000001, 0x00000000, 0x2600, 0x00000001 },	/* SYSREG_MFC_MEMCLK */
	{ 0x17910108, 0x00000001, 0x00000000, 0x1d00, 0x00000001 },	/* SYSREG_NPU0_MEMCLK */
	{ 0x17a10108, 0x00000001, 0x00000000, 0x1d80, 0x00000001 },	/* SYSREG_NPU1_MEMCLK */
	{ 0x10420108, 0x00000001, 0x00000000, 0x0000, 0x00000001 },	/* SYSREG_PERIC0_MEMCLK */
	{ 0x10820108, 0x00000001, 0x00000000, 0x0000, 0x00000001 },	/* SYSREG_PERIC1_MEMCLK */
	{ 0x10030108, 0x00000001, 0x00000000, 0x0000, 0x00000001 },	/* SYSREG_PERIS_MEMCLK */
	{ 0x17620108, 0x00000001, 0x00000000, 0x2b00, 0x00000001 },	/* SYSREG_VRA2_MEMCLK */
	{ 0x15510108, 0x00000001, 0x00000000, 0x2a80, 0x00000000 },	/* SYSREG_VTS_MEMCLK */
	{ 0x1d0230b4, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_CPUCL0_QCH_SCLK */
	{ 0x1a0330b4, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPC_CPUCL0_0_QCH */
	{ 0x1a0330b8, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPC_CPUCL0_1_QCH */
	{ 0x1a0330bc, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPC_CPUCL2_0_QCH */
	{ 0x1a0330c0, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPC_CPUCL2_1_QCH */
	{ 0x1a0330e0, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPMU_CPUCL0_0_QCH */
	{ 0x1a0330e4, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPMU_CPUCL0_1_QCH */
	{ 0x1a0330e8, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPMU_CPUCL2_0_QCH */
	{ 0x1a0330ec, 0x00000007, 0x00000006, 0x0000, 0x003f0002 },	/* QCH_CON_PPMU_CPUCL2_1_QCH */
};

static const struct { u16 at, needs; u32 secure; } chip_areas[] = {	/* from the phone's device tree */
	{ 0x1900, 0, 0x18c62000 }, { 0x1d00, 0, 0x17920204 }, { 0x1d80, 0x1d00, 0x17a20204 }, { 0x1e00, 0, 0x191b0204 },
	{ 0x1e80, 0, 0x17ca0204 }, { 0x1f00, 0x1e80, 0x17f20204 }, { 0x2100, 0, 0x18410204 }, { 0x2200, 0, 0 },
	{ 0x2300, 0, 0x18a10204 }, { 0x2400, 0, 0x17710204 }, { 0x2480, 0, 0x17410204 }, { 0x2500, 0x1e00, 0x17010204 },
	{ 0x2580, 0, 0x18070204 }, { 0x2600, 0, 0x18820204 }, { 0x2a80, 0, 0x15410204 }, { 0x2b00, 0x2480, 0x17610204 },
};
#define CHIP_AREAS	ARRAY_SIZE(chip_areas)

static u32 chip_pmu[0x4000 / 4], chip_values[ARRAY_SIZE(chip_list)];
static bool chip_stored[CHIP_AREAS], chip_ready;	/* who may use the area, by the secure firmware */
static unsigned int chip_late;				/* how often the state is still the old one */

static unsigned int chip_bad;
module_param_named(bad, chip_bad, uint, 0444);
static unsigned int chip_stuck;		/* an area that does not go off */
module_param_named(stuck, chip_stuck, uint, 0644);
static unsigned int chip_says_no;	/* an area the secure firmware keeps to itself */
module_param_named(says_no, chip_says_no, uint, 0644);
static unsigned int chip_refuses;	/* a register that does not take what is written */
module_param_named(refuses, chip_refuses, uint, 0644);

#define chip_wrong(...)	do { chip_bad++; pr_err("rest-chip: " __VA_ARGS__); } while (0)

static void chip_start(void)
{
	unsigned int i;

	for (i = 0; i < CHIP_AREAS; i++)
		chip_pmu[chip_areas[i].at / 4] = chip_pmu[chip_areas[i].at / 4 + 1] = 1;
	for (i = 0; i < ARRAY_SIZE(chip_list); i++)
		chip_values[i] = chip_list[i].before;
	chip_ready = true;
}

static bool chip_power(u16 at) { return !at || (chip_pmu[at / 4 + 1] & 1); }

static int chip_area(u32 at)
{
	int i = CHIP_AREAS;

	while (--i >= 0 && chip_areas[i].at != at)
		;
	return i;
}

static void __iomem *chip_ioremap(phys_addr_t at, size_t size)
{
	unsigned int i;

	if (!chip_ready)
		chip_start();
	if (at == 0x15860000 && size == sizeof(chip_pmu))
		return (void __iomem *)chip_pmu;
	for (i = 0; i < ARRAY_SIZE(chip_list); i++)
		if (chip_list[i].at == at && size == 4)
			return (void __iomem *)&chip_values[i];
	chip_wrong("nobody has anything to do at %pa\n", &at);
	return NULL;
}

static void chip_iounmap(void __iomem *p) { }

static u32 *chip_word(const void __iomem *p, unsigned int *setting)
{
	u32 *w = (u32 __force *)p;

	*setting = w >= chip_values && w < chip_values + ARRAY_SIZE(chip_list) ? w - chip_values : ARRAY_SIZE(chip_list);
	if (*setting < ARRAY_SIZE(chip_list) && !chip_power(chip_list[*setting].area))
		chip_wrong("%#x has no power, the phone would stop here\n", chip_list[*setting].at);
	return w;
}

static u32 chip_readl(const void __iomem *p)
{
	unsigned int i, at;
	u32 *w = chip_word(p, &i);

	if (i == ARRAY_SIZE(chip_list)) {
		at = (w - chip_pmu) * 4;
		if (chip_area(at & ~4) < 0)
			chip_wrong("%#x of the PMU is read\n", at);
		if ((at & 4) && chip_late && !--chip_late) {	/* now it has happened */
			for (i = 0; i < CHIP_AREAS; i++)
				chip_pmu[chip_areas[i].at / 4 + 1] = chip_pmu[chip_areas[i].at / 4];
			for (i = 0; i < ARRAY_SIZE(chip_list); i++)
				if (!chip_power(chip_list[i].area))
					chip_values[i] = chip_list[i].before;
		}
	}
	return *w;
}

static void chip_writel(u32 v, void __iomem *p)
{
	unsigned int i, k, at;
	u32 *w = chip_word(p, &i);
	int area;

	if (i < ARRAY_SIZE(chip_list)) {
		const struct chip_register *c = &chip_list[i];

		if ((v ^ *w) & ~c->mask || ((v & c->mask) != c->wanted && v != c->before))
			chip_wrong("%#x is set to %#x\n", c->at, v);
		if (c->at != chip_refuses)
			*w = v;
		return;
	}
	at = (w - chip_pmu) * 4;
	area = chip_area(at);
	if (area < 0 || (v ^ *w) & ~1 || at == 0x1e00 || at == 0x2100 || at == 0x2200) {
		chip_wrong("%#x of the PMU is set to %#x\n", at, v);
		return;
	}
	if (v & 1) {
		if (!chip_power(chip_areas[area].needs))
			chip_wrong("%#x is switched on without %#x\n", at, chip_areas[area].needs);
	} else {
		if (!chip_stored[area])
			chip_wrong("%#x is switched off, and nobody has told the secure firmware\n", at);
		for (k = 0; k < CHIP_AREAS; k++)
			if (chip_areas[k].needs == at && chip_power(chip_areas[k].at))
				chip_wrong("%#x is switched off before %#x\n", at, chip_areas[k].at);
	}
	*w = at == chip_stuck ? 1 : v;
	chip_late = w[0] == w[1] ? 0 : 3;
}

static void chip_smc(unsigned long what, unsigned long on, unsigned long secure, unsigned long group, unsigned long a4,
		     unsigned long a5, unsigned long a6, unsigned long a7, struct arm_smccc_res *res)
{
	int i = CHIP_AREAS;

	while (--i >= 0 && (chip_areas[i].secure != secure || !secure))
		;
	if (what != 0x82000410 || on > 1 || group != 2 || a4 || a5 || a6 || a7 || i < 0) {
		chip_wrong("the secure firmware is asked for %#lx %lu %#lx %lu\n", what, on, secure, group);
		return;
	}
	if (!chip_power(chip_areas[i].at) || chip_late)
		chip_wrong("the secure firmware reads in %#x, which has no power\n", chip_areas[i].at);
	res->a0 = chip_areas[i].at == chip_says_no ? -1UL : 0;
	if (!res->a0)
		chip_stored[i] = !on;
}

#undef ioremap
#undef iounmap
#undef readl
#undef writel
#undef arm_smccc_smc
#define ioremap		chip_ioremap
#define iounmap		chip_iounmap
#define readl		chip_readl
#define writel		chip_writel
#define arm_smccc_smc	chip_smc
