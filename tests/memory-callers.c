// SPDX-License-Identifier: GPL-2.0-only
/*
 * For run-emulator.py --memory: tells f62_memory who is at work, in the way the patches for
 * the drivers of the graphics chip and the storage do. "0 1": the graphics chip begins.
 */
#include <linux/module.h>

static int say_set(const char *text, const struct kernel_param *kp)
{
	void (*need)(unsigned int who, bool at_work) = __symbol_get("f62_memory_need");
	unsigned int who, at_work;

	if (sscanf(text, "%u %u", &who, &at_work) != 2)
		return -EINVAL;
	if (need) {
		need(who, at_work);
		__symbol_put("f62_memory_need");
	}
	return 0;
}

static const struct kernel_param_ops say_ops = { .set = say_set };
module_param_cb(say, &say_ops, NULL, 0200);
MODULE_DESCRIPTION("Pretends to be the drivers f62_memory hears from");
MODULE_LICENSE("GPL");
