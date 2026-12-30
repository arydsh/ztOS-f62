/* SPDX-License-Identifier: GPL-2.0 */
/* Puts display-chip.c between kernel/display/f62_display.c and the registers it uses. */
#include <linux/io.h>
#include <linux/platform_device.h>

void __iomem *chip_map(struct platform_device *pdev, unsigned int n);
u32 chip_read(const void __iomem *reg);
void chip_write(u32 v, void __iomem *reg);

#define devm_platform_ioremap_resource(pdev, n)	chip_map(pdev, n)
#define RD(reg)		chip_read(reg)
#define WR(v, reg)	chip_write(v, reg)
