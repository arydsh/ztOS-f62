// SPDX-License-Identifier: GPL-2.0-only
/*
 * For test-system.py: lets the link to the emulated phone's storage sleep as the F62's does.
 * The storage is QEMU's and the way there Linux's ufshcd-pci.c, into which this is put. What
 * decides whether the link may sleep, and what tells the memory of it, comes before this: it is
 * cut out of the phone's driver, see ufs-exynos9820.patch. Here it is called from the same places.
 */
static bool asleep;
static unsigned int bad;
module_param(bad, uint, 0444);
MODULE_PARM_DESC(bad, "requests that came while the link slept");

static int chip_init(struct ufs_hba *hba)
{
	struct ufs_clk_info *clki = devm_kzalloc(hba->dev, sizeof(*clki), GFP_KERNEL);

	if (!clki)
		return -ENOMEM;
	clki->name = "none";	/* without one Linux would not call chip_clocks */
	list_add_tail(&clki->list, &hba->clk_list_head);
	if (ufs_clk_gating)
		hba->caps |= UFSHCD_CAP_CLK_GATING | UFSHCD_CAP_HIBERN8_WITH_CLK_GATING;
	return 0;
}

static int chip_enable(struct ufs_hba *hba, enum ufs_notify_change_status status)
{
	if (status == PRE_CHANGE)
		exynos_ufs_stay_awake(hba);
	return 0;
}

static int chip_clocks(struct ufs_hba *hba, bool on, enum ufs_notify_change_status status)
{
	if (on && status == PRE_CHANGE)
		exynos_ufs_tell_memory(true);
	else if (!on && status == POST_CHANGE)
		exynos_ufs_tell_memory(false);
	return 0;
}

static void chip_sleep(struct ufs_hba *hba, enum uic_cmd_dme cmd, enum ufs_notify_change_status status)
{
	if (cmd == UIC_CMD_DME_HIBER_EXIT && status == POST_CHANGE)
		WRITE_ONCE(asleep, false);
	if (cmd == UIC_CMD_DME_HIBER_ENTER && status == PRE_CHANGE)
		WRITE_ONCE(asleep, true);
	else if (cmd == UIC_CMD_DME_HIBER_ENTER)
		ufs_sleeps++;
}

static void chip_request(struct ufs_hba *hba, int tag, bool is_scsi_cmd)
{
	bad += READ_ONCE(asleep);
}

#define CHIP_HOOKS .init = chip_init, .hce_enable_notify = chip_enable, .setup_clocks = chip_clocks, \
	.hibern8_notify = chip_sleep, .setup_xfer_req = chip_request
