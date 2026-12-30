/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * In the emulated phone: a graphics chip that says who it is and starts as the F62's does,
 * and then never finishes anything it is given to draw. That is the worst a chip can do
 * short of stopping the phone, and f62-graphics has to get over it.
 *
 * Its registers are in a piece of memory Linux does not know of. The device tree of the test
 * points there, and so does the power controller's (graphics_chip.py). This program looks at
 * them all the time and does what a chip would do about them.
 *
 *   gpu-chip          be that chip, for ever
 *   gpu-chip <word>   change its world: "off" (no power), "on", or "count" what it was given
 *
 * What it says it is: what the phone's own chip says (its kernel's log and on-phone-graphics.sh
 * look, 2026-12-30), a Mali-G76 r0p0 with twelve cores, which do not follow on one another. What
 * Linux does not print is from Mesa's list of the G76.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sched.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define PLACE 0x50400000UL
enum { POWER = 0x10000 + 0x2104, COUNTS = 0x20000, ALL = 0x21000 };	/* the power controller's word; what this program counts */
enum { JOBS, RESETS, CLEANS, OFFS };

enum { GPU_ID = 0, L2_FEATURES = 0x04, CORE_FEATURES = 0x08, TILER_FEATURES = 0x0c, MEM_FEATURES = 0x10, MMU_FEATURES = 0x14, AS_PRESENT = 0x18,
	JS_PRESENT = 0x1c, INT_RAWSTAT = 0x20, INT_CLEAR = 0x24, COMMAND = 0x30, MAX_THREADS = 0xa0, MAX_WORKGROUP = 0xa4, MAX_BARRIER = 0xa8,
	THREAD_FEATURES = 0xac, TEXTURE_FEATURES = 0xb0, JS_FEATURES = 0xc0, PRESENT = 0x100, READY = 0x140, PWRON = 0x180, PWROFF = 0x1c0,
	COHERENCY_FEATURES = 0x300, SLOTS = 0x1800 };
enum { RESET_COMPLETED = 1 << 8, CLEAN_COMPLETED = 1 << 17 };

static volatile uint32_t *mem;
#define AT(offset) mem[(offset) / 4]

static void setup(void)
{
	static const uint32_t is[][2] = {
		{ GPU_ID, 0x72110000 }, { L2_FEATURES, 0x07120206 }, { TILER_FEATURES, 0x809 }, { MEM_FEATURES, 0x301 }, { MMU_FEATURES, 0x2830 },
		{ AS_PRESENT, 0xff }, { JS_PRESENT, 7 }, { MAX_THREADS, 0x300 }, { MAX_WORKGROUP, 0x180 }, { MAX_BARRIER, 0x180 },
		{ THREAD_FEATURES, 0x0a040400 }, { TEXTURE_FEATURES, 0x00fe001e }, { TEXTURE_FEATURES + 4, 0xffff }, { TEXTURE_FEATURES + 8, 0x9f81ffff },
		{ JS_FEATURES, 0x20e }, { JS_FEATURES + 4, 0x1fe }, { JS_FEATURES + 8, 0x7e },
		{ PRESENT, 0x770077 }, { PRESENT + 0x10, 1 }, { PRESENT + 0x20, 1 }, { COHERENCY_FEATURES, 0 }, { POWER, 1 },
	};

	for (int i = 0; i < ALL / 4; i++)
		mem[i] = 0;
	for (unsigned i = 0; i < sizeof(is) / sizeof(*is); i++)
		AT(is[i][0]) = is[i][1];
}

static uint32_t take(uint32_t offset)	/* a register that is written to give an order */
{
	uint32_t v = AT(offset);

	if (v)
		AT(offset) = 0;
	return v;
}

static void look(void)
{
	/* the order comes after what is cleared, so it is looked at before that */
	uint32_t order = take(COMMAND), clear = take(INT_CLEAR);

	AT(INT_RAWSTAT) &= ~clear;
	if (order == 1 || order == 2) {	/* reset */
		for (int part = 0; part < 3; part++)
			AT(READY + 0x10 * part) = 0;
		for (int slot = 0; slot < 3; slot++)
			AT(SLOTS + 0x80 * slot + 0x24) = AT(SLOTS + 0x80 * slot + 0x60) = 0;
		AT(COUNTS + 4 * RESETS)++;
		AT(INT_RAWSTAT) |= RESET_COMPLETED;
	} else if (order == 7 || order == 8) {
		AT(COUNTS + 4 * CLEANS)++;
		AT(INT_RAWSTAT) |= CLEAN_COMPLETED;
	}
	for (int part = 0; part < 3; part++) {	/* cores, tiler, cache */
		uint32_t on = take(PWRON + 0x10 * part), off = take(PWROFF + 0x10 * part);

		if (off)
			AT(READY + 0x10 * part) &= ~off;
		if (on)
			AT(READY + 0x10 * part) |= on & AT(PRESENT + 0x10 * part);
		if (off && part == 2)
			AT(COUNTS + 4 * OFFS)++;
	}
	for (int slot = 0; slot < 3; slot++) {	/* something to draw: it begins, and that is all */
		uint32_t s = SLOTS + 0x80 * slot;

		if (AT(s + 0x60) == 1 && AT(s + 0x24) != 8) {
			AT(s) = AT(s + 0x40);
			AT(s + 4) = AT(s + 0x44);
			AT(s + 0x24) = 8;	/* at work */
			AT(COUNTS + 4 * JOBS)++;
			AT(s + 0x60) = 0;
		}
	}
	__sync_synchronize();
}

int main(int argc, char **argv)
{
	int fd = open("/dev/mem", O_RDWR | O_SYNC), idle = 0;

	mem = mmap(NULL, ALL, PROT_READ | PROT_WRITE, MAP_SHARED, fd, PLACE);
	if (mem == MAP_FAILED) {
		perror("gpu-chip: /dev/mem");
		return 1;
	}
	if (argc > 1) {
		if (!strcmp(argv[1], "count"))
			printf("%u jobs, %u resets, %u cleans, %u times off\n", AT(COUNTS), AT(COUNTS + 4), AT(COUNTS + 8), AT(COUNTS + 12));
		else
			AT(POWER) = !strcmp(argv[1], "on");
		return 0;
	}
	setup();
	/* Linux waits 10 ms for a reset, so it has to look often; but only while there is a driver:
	 * before the first order and long after the last one, every 5 ms is enough */
	for (;;) {
		uint32_t before = AT(COMMAND) | AT(INT_CLEAR);

		for (int i = 0; i < 3; i++)
			before |= AT(PWRON + 0x10 * i) | AT(PWROFF + 0x10 * i) | AT(SLOTS + 0x80 * i + 0x60);
		if (before)
			look();
		idle = before ? 0 : idle + 1;
		if (idle > 200000)
			usleep(2000);
		else
			sched_yield();
	}
}
