// SPDX-License-Identifier: GPL-2.0
/*
 * The Wi-Fi half of the F62's radio chip, for the emulated phone of test-system.py. It is
 * built together with Linux's simulated radios (radio_chip.py), under the name of the driver
 * for the PCI port the chip is on. As on the phone, the chip appears there when that is loaded.
 */
#include <linux/etherdevice.h>
#include <linux/pci.h>

int radio_chip_on(void);
struct device *radio_chip(void);

/* the one the maker of the phone's radio module has put into all of them */
extern const u8 radio_chip_address[ETH_ALEN];
const u8 radio_chip_address[ETH_ALEN] = { 0x00, 0x90, 0x4c, 0x30, 0x50, 0x01 };

static struct pci_dev *chip;

int radio_chip_on(void)
{
	struct pci_bus *bus = NULL;

	pci_lock_rescan_remove();
	while ((bus = pci_find_next_bus(bus)))
		pci_rescan_bus(bus);
	pci_unlock_rescan_remove();
	chip = pci_get_domain_bus_and_slot(0, 1, 0);
	return chip ? 0 : -ENODEV;
}

struct device *radio_chip(void)
{
	return &chip->dev;
}
