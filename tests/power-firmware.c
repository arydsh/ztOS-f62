/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * In the emulated phone: what the F62's power firmware (APM) does about the speed of the
 * processor, the memory, the buses and the display. QEMU has nothing of the kind, so this program answers in its place, in a piece
 * of memory Linux does not know of. The device tree of the test points there (`places`
 * in run-emulator.py).
 *
 *   power-firmware           set the memory up, then answer requests, for ever
 *   power-firmware setup     only set it up again
 *   power-firmware buzz=<ms>,<percent>... wait=<ms>... clock=<seconds since 1970>...
 *                            not the firmware but a program: let the vibration motor run,
 *                            wait, set the clock. Says what went wrong
 *
 * The layout and the tables are those read from an SM-E625F on 29 and 30 December 2026; what
 * is about other parts of the chip is left out. For memory, buses and display the table is
 * there byte by byte, and what their clocks say at each speed is written down here once
 * more: f62_memory has to find it in the table. It answers as the real one does on
 * channel 0: {domain, kHz, 0, 0} with the sequence number in bits 16-21 of the first
 * word, copied into the answer; the speed is reached by the time the answer is there.
 *
 * Every message is recorded as it came, for the test to judge.
 *
 * On channel 2 it answers for the power chip. When a register is read, the supplies of the
 * three groups have the voltage the table gives for their speed; which supply feeds which
 * group is made up here. The chip's clock goes on, and can be read and set as Samsung's
 * driver does it. These messages are recorded as well, and all the registers are in memory
 * for the test: 1024 bytes for each part of the chip, four for each register.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/rtc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sched.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define PLACE 0x50000000UL
enum { MAILBOX = 0x40000, SMALL = 0x50000, MIDDLE = 0x60000, BIG = 0x70000, CONTROL = 0x80000, CHIP = 0x90000, CLOCKS = 0xa0000,
	RECORD = 0x100000, CHIP_RECORD = 0x180000, ALL = 0x200000 };
/* words at CONTROL; the longest pause between two beats, in ms; and for the power chip */
enum { MODE, COUNT, BEATS, DOORBELLS, PAUSE, PAUSE_AT, CHIP_MODE, CHIP_COUNT, NUMBER };
enum { NORMAL, SILENT, DEAF, CONFUSED };	/* MODE: no answer; answers but does nothing; answers to nobody */
enum { REFUSES = CONFUSED };			/* CHIP_MODE: the same, but at last an error is the answer */
enum { CHANNELS = 0x5f0c, INITDATA = 0x7000, TABLES = 0x29000 };
enum { RECORDS = 8192, WORDS = 8 };

static volatile uint32_t *mem;
#define AT(offset) mem[(offset) / 4]

static const struct domain { int number, start, table, n; uint32_t kv[24][2]; } domains[] = {
	{ 2, 9, 0x324, 19, { {2106000, 1137500}, {2002000, 1068750}, {1950000, 1037500}, {1846000, 1000000}, {1742000, 950000},
		{1586000, 868750}, {1456000, 825000}, {1300000, 775000}, {1157000, 731250}, {1053000, 700000}, {949000, 675000},
		{806000, 637500}, {650000, 600000}, {546000, 587500}, {442000, 556250}, {351000, 537500}, {247000, 537500},
		{182000, 537500}, {130000, 537500} } },
	{ 3, 11, 0x428, 19, { {2400000, 1056250}, {2314000, 1006250}, {2210000, 956250}, {2106000, 906250}, {2002000, 875000},
		{1898000, 843750}, {1794000, 812500}, {1690000, 775000}, {1586000, 750000}, {1508000, 737500}, {1404000, 718750},
		{1222000, 687500}, {1066000, 650000}, {962000, 631250}, {845000, 618750}, {754000, 606250}, {650000, 581250},
		{507000, 581250}, {377000, 581250} } },
	{ 4, 15, 0x548, 24, { {3016000, 1275000}, {2912000, 1187500}, {2808000, 1112500}, {2730000, 1068750}, {2600000, 1037500},
		{2530000, 1000000}, {2470000, 975000}, {2340000, 918750}, {2236000, 893750}, {2080000, 856250}, {1976000, 818750},
		{1820000, 787500}, {1664000, 743750}, {1560000, 718750}, {1456000, 700000}, {1378000, 687500}, {1248000, 675000},
		{1144000, 662500}, {1040000, 631250}, {936000, 625000}, {819000, 612500}, {728000, 600000}, {624000, 587500},
		{520000, 581250} } },
};

/* the phone's own, and what the central clock block says at each speed: PLLs, selectors, dividers */
static const struct { int at; const char *bytes; } real[] = {
	{ 0x000,	/* the heads of memory and buses */
		"000a050301013a960100b34824aa000000006801a801740101050a000505b8df000029b824aac0a324aa7002b8028402" },
	{ 0x090,	/* of the display */
		"0605030002012b8201008e2f24aa00000000ec060407f406" },
	{ 0x168,	/* what belongs to the first two */
		"f8012802600228102418138b0000000600000001000001000101000200010200030001040009050101010906010101090701010109080101010909010101e673"
		"b0f31f006a4d0c00c8ef1f0058d30b00d05f1b0008100b00b87b1700b84c0a0040a1140068890900f0780f00ecf60800c8e40c0044950800a0500a0070640800"
		"d05408009c330800886c06009c3308004001c0abf4ff0a000003e30100039e0100055002000338010103d40101038601010338010203f8010204060200000000"
		"200124aa00000c0000041f0100041f0100041f0100041f0100041f010003ea000003c30000039c0000037e0001040301010384000203c000c00124aa00000200"
		"0004b300000462000c105c1068107c1080100818501801186a186e18000202010000010000000203010502000201000000030003000103030101020101050201"
		"070301010100010401040f070404dc42f025080046590b00801a06003cba0900f8120400560f0900400d030082de0800a086010082de0800" },
	{ 0x6ec,	/* and to the third */
		"40100010c41893fe0001000300000101010301010301021f00c4090008100b00f025080022650a00c8140500ecf60800400d030082de0800700b020082de0800" }
};
#define ON 0x80000010
static const struct clocks { int number, registers[9]; struct { uint32_t khz, is[9]; } at[10]; } clocks[] = {
	{ 0, { 0x120, 0x1c0, 0x1028, 0x1824 }, {
		{ 2094000, { ON | 0x11f0400, ON | 0xb30400, 6, 0 } }, { 2093000, { ON | 0x11f0400, ON | 0x620400, 0, 0 } },
		{ 1794000, { ON | 0x11f0400, ON | 0x620400, 1, 0 } }, { 1539000, { ON | 0x11f0400, ON | 0x620400, 2, 0 } },
		{ 1352000, { ON | 0x11f0400, ON | 0x620400, 4, 0 } }, { 1014000, { ON | 0x0ea0300, ON | 0x620400, 1, 1 } },
		{ 845000, { ON | 0x0c30300, ON | 0x620400, 1, 1 } }, { 676000, { ON | 0x09c0300, ON | 0x620400, 1, 1 } },
		{ 546000, { ON | 0x07e0300, ON | 0x620400, 1, 1 } }, { 421000, { ON | 0x1030401, ON | 0x620400, 1, 1 } } } },
	{ 1, { 0x100c, 0x105c, 0x1068, 0x107c, 0x1080, 0x1808, 0x1850, 0x1868, 0x186c }, {
		{ 534000, { 0, 2, 2, 1, 0, 0, 1, 0, 0 } }, { 400000, { 2, 3, 1, 5, 2, 0, 2, 0, 0 } }, { 267000, { 0, 3, 0, 3, 0, 1, 3, 1, 1 } },
		{ 200000, { 2, 1, 1, 5, 2, 1, 7, 1, 1 } }, { 100000, { 1, 0, 1, 4, 1, 4, 15, 4, 4 } } } },
	{ 6, { 0x1040, 0x1000, 0x18c4 }, {
		{ 640000, { 0, 1, 0 } }, { 534000, { 3, 0, 0 } }, { 333000, { 1, 1, 1 } }, { 200000, { 3, 1, 1 } }, { 134000, { 3, 1, 2 } } } },
};

static uint32_t pll(uint32_t khz)	/* 26 MHz * M / (3 << S), as on the phone */
{
	uint32_t s = 0;

	while (s < 3 && khz * (3 << s) % 26000)
		s++;
	if (s == 3)	/* 2400 MHz: the phone's PLL says 2400.666 as well */
		s = 0;
	return 0xa0000310 | ((khz * (3 << s) + 13000) / 26000) << 16 | s;
}

static void reach(int number, uint32_t khz)
{
	uint32_t second = AT(SMALL + 0x1008) & 1;

	for (int c = 0; c < 3; c++)
		for (int i = 0; i < 10 && clocks[c].number == number; i++)
			for (int r = 0; r < 9 && clocks[c].at[i].khz == khz && clocks[c].registers[r]; r++)
				AT(CLOCKS + clocks[c].registers[r]) = clocks[c].at[i].is[r];
	if (number == 2) {	/* it has two, and takes turns */
		AT(SMALL + (second ? 0x160 : 0x100)) = pll(khz);
		AT(SMALL + 0x1008) = !second;
		AT(SMALL + (second ? 0x100 : 0x160)) = 0;
	} else if (number == 3) {
		AT(MIDDLE + 0x120) = pll(khz);
	} else if (number == 4) {
		AT(BIG + 0x120) = pll(khz);
	}
}

static void setup(void)
{
	static const uint32_t channel0[18] = { 0, 1, 4, 1, 0x7908, 0x790c, 0x7910, 0, 0, 0, 0x7808, 0x780c, 0x7810, 15, 16, 1, 0xa5900000, 1 };

	for (int i = 0; i < 0x30000 / 4; i++)
		mem[i] = 0;
	AT(INITDATA + 8) = CHANNELS;
	AT(INITDATA + 24) = 11;
	for (uint32_t c = 0; c < 11; c++)	/* the others are there, with queues of their own */
		for (int i = 0; i < 18; i++)
			AT(CHANNELS + 72 * c + 4 * i) = i == 0 ? c : (i >= 4 && i <= 12 && channel0[i]) ? channel0[i] + 0x200 * c : channel0[i];
	for (unsigned d = 0; d < sizeof(domains) / sizeof(*domains); d++) {
		const struct domain *m = &domains[d];

		AT(TABLES + 24 * m->number) = m->number | m->n << 8;
		AT(TABLES + 24 * m->number + 8) = m->start;
		AT(TABLES + 24 * m->number + 20) = m->table;
		for (int i = 0; i < m->n; i++) {
			AT(TABLES + m->table + 8 * i) = m->kv[i][0];
			AT(TABLES + m->table + 8 * i + 4) = m->kv[i][1];
		}
	}
	for (unsigned i = 0; i < sizeof(real) / sizeof(*real); i++)
		for (unsigned k = 0, byte; sscanf(real[i].bytes + 2 * k, "%2x", &byte) == 1; k++)
			AT(TABLES + real[i].at + (k & ~3u)) |= byte << 8 * (k & 3);
	for (int i = 0; i < 0x8000; i += 4)
		AT(CLOCKS + i) = 0;
	reach(0, 2093000);
	reach(1, 534000);
	reach(6, 534000);
	AT(SMALL + 0x1008) = 0;	/* so that the second one runs, as S-Boot leaves it */
	reach(2, 1053000);
	reach(3, 1222000);
	reach(4, 1378000);
}

static int level(int number, uint32_t khz)
{
	for (unsigned d = 0; d < sizeof(domains) / sizeof(*domains); d++)
		for (int i = 0; i < domains[d].n; i++)
			if (domains[d].number == number && domains[d].kv[i][0] == khz)
				return 1;
	for (int c = 0; c < 3; c++)
		for (int i = 0; i < 10; i++)
			if (clocks[c].number == number && khz && clocks[c].at[i].khz == khz)
				return 1;
	return 0;
}

static uint32_t ms(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void answer_all(void)
{
	uint32_t in, out, w[4], mode = AT(CONTROL + 4 * MODE);

	while (mode != SILENT && (in = AT(0x7908)) != AT(0x790c) && in < 15) {
		uint32_t n = AT(CONTROL + 4 * COUNT), at = RECORD + 4 * WORDS * (n % RECORDS);

		for (int i = 0; i < 4; i++)
			w[i] = AT(0x7910 + 16 * in + 4 * i);
		AT(at) = ms();
		for (int i = 0; i < 4; i++)
			AT(at + 4 + 4 * i) = w[i];
		AT(at + 20) = mode;
		AT(CONTROL + 4 * COUNT) = n + 1;
		if (mode == NORMAL && w[2] == 0 && level(w[0] & 0x3f, w[1]))
			reach(w[0] & 0x3f, w[1]);
		if (mode == CONFUSED)
			w[0] &= ~(0x3fu << 16);
		out = AT(0x780c) % 15;
		for (int i = 0; i < 4; i++)
			AT(0x7810 + 16 * out + 4 * i) = w[i];
		__sync_synchronize();
		AT(0x780c) = (out + 1) % 15;
		AT(0x7908) = (in + 1) % 15;
	}
}

static uint32_t setting(int number)	/* 300 mV and 6.25 mV for each count */
{
	uint32_t v = AT(number == 2 ? SMALL + (AT(SMALL + 0x1008) & 1 ? 0x100 : 0x160) : number == 3 ? MIDDLE + 0x120 : BIG + 0x120);
	uint32_t khz = 26000 * (v >> 16 & 0x3ff) / ((v >> 8 & 0x3f) << (v & 7));

	for (unsigned d = 0; d < sizeof(domains) / sizeof(*domains); d++)
		for (int i = 0; i < domains[d].n && domains[d].number == number; i++)
			if (domains[d].kv[i][0] <= khz)
				return (domains[d].kv[i][1] - 300000) / 6250;
	return 0;
}

/* --- the power chip --- */

enum { TOP, SUPPLIES, CLOCK, READ = 0, WRITE, UPDATE, READ_MORE, WRITE_MORE };
#define REGISTER(part, n) AT(CHIP + 1024 * (part) + 4 * ((n) & 0xff))
static time_t clock_from = 1798616296;	/* its clock at the start: 30 December 2026, 07:38:16 */

static void setup_chip(void)
{
	REGISTER(TOP, 0) = 0x12;
	for (int i = 0; i < 0x100; i++)
		REGISTER(SUPPLIES, i) = 0x50;
	REGISTER(SUPPLIES, 0x60) = 0x3c;	/* the motor's: off */
	REGISTER(CLOCK, 0) = 2;
	REGISTER(CLOCK, 1) = 0x93;
	REGISTER(CLOCK, 3) = 0xf0;
}

static void clock_update(uint32_t bits)	/* 1: the time into the registers, 2: from there */
{
	time_t now = clock_from + ms() / 1000;
	struct tm t;

	if (bits & 1) {
		gmtime_r(&now, &t);
		int v[7] = { t.tm_sec, t.tm_min, t.tm_hour | (t.tm_hour > 11 ? 0x40 : 0), 1 << t.tm_wday, t.tm_mday, t.tm_mon + 1, t.tm_year - 100 };

		for (int i = 0; i < 7; i++)
			REGISTER(CLOCK, 5 + i) = v[i];
	} else if (bits & 2) {
		t = (struct tm){ .tm_sec = REGISTER(CLOCK, 5), .tm_min = REGISTER(CLOCK, 6), .tm_hour = REGISTER(CLOCK, 7) & 0x1f,
				 .tm_mday = REGISTER(CLOCK, 9), .tm_mon = REGISTER(CLOCK, 10) - 1, .tm_year = REGISTER(CLOCK, 11) + 100 };
		clock_from = timegm(&t) - ms() / 1000;
	}
}

static uint32_t chip_does(uint32_t a, uint32_t b, uint32_t *more)	/* the second word of its answer */
{
	uint32_t part = a >> 8 & 0xf, n = a & 0xff, what = b & 0xff, value = b >> 8 & 0xff, mask = b >> 16 & 0xff;
	uint32_t mode = AT(CONTROL + 4 * CHIP_MODE);

	if (part > CLOCK || a >> 12 & 0xf || what > WRITE_MORE || mode == REFUSES)
		return b | 1u << 24;
	if (what == READ)
		return part == SUPPLIES && (n == 0x21 || n == 0x24 || n == 0x27) ? setting(n == 0x21 ? 4 : n == 0x24 ? 3 : 2) << 8 : REGISTER(part, n) << 8;
	if (what == READ_MORE) {
		more[0] = more[1] = 0;
		for (uint32_t i = 0; i < value && i < 8; i++)
			more[i / 4] |= REGISTER(part, n + i) << 8 * (i % 4);
		return b;
	}
	if (mode == DEAF)
		return b;
	if (what == WRITE || what == UPDATE)
		REGISTER(part, n) = what == WRITE ? value : (REGISTER(part, n) & ~mask) | (value & mask);
	else
		for (uint32_t i = 0; i < value && i < 8; i++)
			REGISTER(part, n + i) = more[i / 4] >> 8 * (i % 4) & 0xff;
	if (part == CLOCK && n == 2) {
		clock_update(value & mask);
		REGISTER(CLOCK, 2) = 0;
	}
	return b;
}

static void answer_power_chip(void)
{
	const uint32_t q = 2 * 0x200;	/* where setup() put channel 2 */
	uint32_t in, out, w[4];

	while (AT(CONTROL + 4 * CHIP_MODE) != SILENT && (in = AT(0x7908 + q)) != AT(0x790c + q) && in < 15) {
		uint32_t n = AT(CONTROL + 4 * CHIP_COUNT), at = CHIP_RECORD + 4 * WORDS * (n % (RECORDS / 2));

		for (int i = 0; i < 4; i++)
			w[i] = AT(0x7910 + q + 16 * in + 4 * i);
		AT(at) = ms();
		for (int i = 0; i < 4; i++)
			AT(at + 4 + 4 * i) = w[i];
		AT(CONTROL + 4 * CHIP_COUNT) = n + 1;
		w[1] = chip_does(w[0], w[1], &w[2]);
		out = AT(0x780c + q) % 15;
		for (int i = 0; i < 4; i++)
			AT(0x7810 + q + 16 * out + 4 * i) = w[i];
		__sync_synchronize();
		AT(0x780c + q) = (out + 1) % 15;
		AT(0x7908 + q) = (in + 1) % 15;
	}
}

/* --- a program that uses the driver for the power chip --- */

static int buzz(int length, int percent)
{
	unsigned long has[FF_MAX / 64 + 1] = { 0 };
	struct ff_effect e = { .type = FF_RUMBLE, .id = -1, .replay.length = length, .u.rumble = { .strong_magnitude = percent * 0xffff / 100 } };
	char name[32];
	static int fd = -1;	/* stays open: when it is closed the motor stops */

	for (int i = 0; fd < 0 && i < 16; i++) {
		sprintf(name, "/dev/input/event%d", i);
		fd = open(name, O_RDWR);
		if (fd >= 0 && (ioctl(fd, EVIOCGBIT(EV_FF, sizeof(has)), has) < 0 || !(has[FF_RUMBLE / 64] >> FF_RUMBLE % 64 & 1))) {
			close(fd);
			fd = -1;
		}
	}
	return fd < 0 || ioctl(fd, EVIOCSFF, &e) || write(fd, &(struct input_event){ .type = EV_FF, .code = e.id, .value = 1 }, sizeof(struct input_event)) < 0;
}

static int set_clock(long seconds)
{
	int fd = open("/dev/rtc0", O_RDONLY), failed;
	time_t s = seconds;
	struct tm t = *gmtime(&s);
	struct rtc_time r = { .tm_sec = t.tm_sec, .tm_min = t.tm_min, .tm_hour = t.tm_hour, .tm_mday = t.tm_mday, .tm_mon = t.tm_mon, .tm_year = t.tm_year };

	failed = fd < 0 || ioctl(fd, RTC_SET_TIME, &r);
	if (fd >= 0)
		close(fd);
	return failed;
}

static int use(char **arg)
{
	int failed = 0;

	for (; *arg; arg++) {
		char *v = strchr(*arg, '='), *percent = strchr(*arg, ',');

		errno = 0;
		if (!strncmp(*arg, "buzz=", 5) && percent && buzz(atoi(v + 1), atoi(percent + 1)))
			failed = printf("%s: %s\n", *arg, errno ? strerror(errno) : "no such motor");
		else if (!strncmp(*arg, "wait=", 5))
			usleep(1000 * atoi(v + 1));
		else if (!strncmp(*arg, "clock=", 6) && set_clock(atol(v + 1)))
			failed = printf("%s: %s\n", *arg, strerror(errno));
	}
	return failed != 0;
}

int main(int argc, char **argv)
{
	int fd;

	if (argc > 1 && strchr(argv[1], '='))
		return use(argv + 1);
	fd = open("/dev/mem", O_RDWR | O_SYNC);
	mem = mmap(NULL, ALL, PROT_READ | PROT_WRITE, MAP_SHARED, fd, PLACE);
	if (mem == MAP_FAILED) {
		perror("power-firmware: /dev/mem");
		return 1;
	}
	setup();
	if (argc > 1 && !strcmp(argv[1], "setup"))
		return 0;
	argv[0][0] = '@';	/* systemd then lets it live to the end: the kernel's last request comes after that */
	for (int i = 0; i < NUMBER; i++)
		AT(CONTROL + 4 * i) = 0;
	setup_chip();
	mlockall(MCL_CURRENT | MCL_FUTURE);
	cpu_set_t small;	/* the test looks at how fast the others run when nothing is to be done */
	CPU_ZERO(&small);
	for (int i = 0; i < 4; i++)
		CPU_SET(i, &small);
	sched_setaffinity(0, sizeof(small), &small);
	sched_setscheduler(0, SCHED_FIFO, &(struct sched_param){ .sched_priority = 50 });
	for (uint32_t last = ms(), now; ; last = now) {
		uint32_t rung = AT(MAILBOX + 8);

		now = ms();
		if (now - last > AT(CONTROL + 4 * PAUSE)) {
			AT(CONTROL + 4 * PAUSE) = now - last;
			AT(CONTROL + 4 * PAUSE_AT) = now;
		}
		AT(CONTROL + 4 * BEATS)++;
		if (rung || AT(CONTROL + 4 * MODE) == NORMAL) {	/* back to normal: what came meanwhile is still done */
			AT(MAILBOX + 8) = 0;
			AT(CONTROL + 4 * DOORBELLS) |= rung;
			answer_all();
			answer_power_chip();
		}
		usleep(300);
	}
}
