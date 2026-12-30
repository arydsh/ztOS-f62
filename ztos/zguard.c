/* SPDX-License-Identifier: GPL-3.0-or-later */
/*
 * zguard: the Galaxy F62's watchdog and heat guard, while ztOS runs.
 *
 *   zguard                  the guard; stays until it is told to stop
 *   zguard look             the watchdog and the temperatures, once
 *   zguard restart-in <s>   let the watchdog restart the phone in s seconds
 *
 * It does the work of wdt-pet.sh and zthermal.sh (f62-port/initramfs, and
 * kernel/beyond1lte of github.com/x13alx/ztOS-beyond1lte f7c94c8, GPL-3.0, which
 * came from omonullos-beyondx) in one program that needs no other: scripts start
 * a few dozen programs a second for it, and a phone short of memory may not be
 * able to start any.
 *
 * Watchdog: uniLoader arms the one at 0x10050000 for 30 s. It is reloaded every 5 s.
 * When this stops, for whatever reason, the phone restarts into recovery.
 * On purpose: touch /run/zboot.nopet
 *
 * Heat: nothing else limits it. The hottest of the chip's own sensors decides. They are
 * read four times a second, and a hundred times while the speed is above S-Boot's: with
 * all cores at the top the chip gets 14 C hotter within 40 ms.
 *
 * If f62_cpufreq.ko is loaded, how fast the processor may run (see "the processor's
 * speed" below): up to what /etc/ztos/f62-speed names while the phone is cool, S-Boot's
 * speeds at 82 C at the latest, and less than those if it stays above 75 C. The driver
 * itself goes back to S-Boot's speeds when it has not heard from here for 3 s.
 *
 * With or without it, in case that does not help:
 *   75 C  every task is kept on the four small cores (cpu0-3)
 *   85 C  the user's session is paused as well
 *   95 C  for a second: restart through the watchdog, into recovery
 * Both end below 60 C. While the speeds obey, the first two come at 85 C and 90 C. If no
 * sensor can be read, tasks stay on the small cores, at S-Boot's speeds.
 *
 *   kill -HUP       reads /etc/ztos/f62-speed again
 *
 * It writes to one register only, the watchdog's counter.
 */
#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* tests/test-guard.sh builds it with other places */
#ifndef MEM
#define MEM "/dev/mem"
#define KMSG "/dev/kmsg"
#define PROC "/proc"
#define FREEZE "/sys/fs/cgroup/user.slice/cgroup.freeze"
#define SYSRQ "/proc/sysrq-trigger"
#define NOPET "/run/zboot.nopet"
#define STATE "/run/zguard"
#define DRIVER "/sys/module/f62_cpufreq/parameters"
#define MOST "/etc/ztos/f62-speed"
#define SECOND 1000000000L	/* how long a second is, in ns */
#endif
#define PER_SECOND 4	/* this often it looks after everything */
#ifndef LOOKS
#define LOOKS 25	/* and this many times as often at the temperature, while the speed obeys; the sensors have a new value every 10 ms */
#endif

#define WDT 0x10050000UL
#define TMU_TOP 0x10090000UL	/* sensors 0-10: 4 and 5 are at the middle cores, 7-10 at the big ones */
#define TMU_SUB 0x100a0000UL	/* sensors 1-4 and 9 graphics, 8 camera */
#define PERIS 0x10022000UL	/* clock gates: 0x48 for SUB, 0x4c for TOP */

enum { WTCON = 0, WTDAT = 1, WTCNT = 2 };	/* in 32-bit words */
enum { SOFT = 75, HARD = 85, CRIT = 95, CLEAR = 60 };
#define SMALL_CORES 0x0f
#define ALL_CORES 0xff

static volatile sig_atomic_t quit, reread = 1;
static volatile uint32_t *wdt, *top, *sub;

static void say(const char *format, ...)
{
	char line[200];
	va_list args;
	int n = snprintf(line, sizeof(line), "zboot| zguard: ");

	va_start(args, format);
	n += vsnprintf(line + n, sizeof(line) - n, format, args);
	va_end(args);
	if (n > (int)sizeof(line) - 2)
		n = sizeof(line) - 2;
	line[n++] = '\n';

	int fd = open(KMSG, O_WRONLY | O_APPEND | O_CLOEXEC);
	if (fd < 0 || write(fd, line, n) != n)
		fprintf(stderr, "%.*s", n, line);
	if (fd >= 0)
		close(fd);
}

static bool put(const char *path, const char *text)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	bool ok = fd >= 0 && write(fd, text, strlen(text)) == (ssize_t)strlen(text);

	if (fd >= 0)
		close(fd);
	return ok;
}

/* one page of registers; `writable` only for the watchdog */
static volatile uint32_t *map(int fd, unsigned long address, bool writable)
{
	void *p = mmap(NULL, 4096, PROT_READ | (writable ? PROT_WRITE : 0), MAP_SHARED, fd, address);

	return p == MAP_FAILED ? NULL : p;
}

/* --- the watchdog --- */

static bool armed(void)	/* as uniLoader set it up: enabled (bit 5), resets (bit 0) */
{
	return wdt && (wdt[WTCON] & 0x21) == 0x21 && wdt[WTDAT];
}

static void restart_in(unsigned seconds)	/* 30 s are WTDAT counts; the counter has 16 bits */
{
	unsigned long count = (unsigned long)wdt[WTDAT] * seconds / 30;

	wdt[WTCNT] = count > 0xffff ? 0xffff : count ? count : 1;
}

/* --- the sensors --- */

struct sensor { int number, c25, c85; };	/* the codes it gave at 25 C and 85 C in the factory */
struct block { volatile uint32_t *reg; bool two; int n; struct sensor s[11]; };
static struct block blocks[2];
static int n_blocks;

static void add_block(volatile uint32_t *reg, const int *numbers, int n)
{
	struct block *b = &blocks[n_blocks++];

	b->reg = reg;
	b->two = reg[0] >> 23 & 1;
	b->n = n;
	for (int i = 0; i < n; i++) {
		uint32_t trim = reg[numbers[i]];
		b->s[i] = (struct sensor){ numbers[i], trim & 0x1ff, trim >> 9 & 0x1ff };
	}
}

static int celsius(const struct block *b, const struct sensor *s)
{
	int code = b->reg[0x84 / 4 + s->number / 2] >> 16 * (s->number % 2) & 0x1ff;

	if (b->two && s->c85 > s->c25)
		return (code - s->c25) * 60 / (s->c85 - s->c25) + 25;
	return code - s->c25 + 25;
}

#define NOTHING (-1000)
static int hottest(char *list, size_t size)	/* readings no chip can have are left out */
{
	int max = NOTHING, n = 0;

	for (int i = 0; i < n_blocks; i++)
		for (int k = 0; k < blocks[i].n; k++) {
			int t = celsius(&blocks[i], &blocks[i].s[k]);
			if (list && n < (int)size)
				n += snprintf(list + n, size - n, " %d", t);
			if (t >= -30 && t <= 130 && t > max)
				max = t;
		}
	return max;
}

static bool gate_off(uint32_t v)	/* only when MANUAL (bit 20) is set and CG_VALUE (bit 21) is not */
{
	return (v >> 20 & 3) == 1;
}

/* Reading a block whose clock is off hangs the phone, so the gates come first. */
static void find_sensors(int fd)
{
	static const int in_top[] = { 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, in_sub[] = { 1, 2, 3, 4, 8, 9 };
	volatile uint32_t *gates = map(fd, PERIS, false);

	if (!gates || gate_off(gates[0x4c / 4])) {
		say("the sensors' clock is off; tasks stay on the small cores");
		return;
	}
	if ((top = map(fd, TMU_TOP, false)))
		add_block(top, in_top, 11);
	if (gates[0x48 / 4] == gates[0x4c / 4] && (sub = map(fd, TMU_SUB, false)))
		add_block(sub, in_sub, 6);
}

/* --- the processor's speed --- */

/*
 * One step for all three groups of cores:
 *   0           the most that is allowed at all, from MOST
 *   BOOT_STEP   S-Boot's speeds, where it begins
 *   LAST_STEP   the lowest speeds there are
 *
 * More than S-Boot's speeds: up to 74 C for a while if the last minute was cool, and 68 C
 * if the phone is warm all through. Less than S-Boot's speeds: only from 75 C on, where the
 * tasks would otherwise have to leave the fast cores; with S-Boot's speeds alone, full load
 * took the phone there within a minute and a half. (Samsung's kernel begins at 83 C, but it
 * also knows how warm the case is.)
 *
 * As measured on the phone (tests/on-phone-speed.py): of the heat of its own cores each
 * corner of the chip has a third within 10 ms, two thirds within 80 ms, and the rest, with
 * that of the other cores, in some seconds. Hence the hundred looks a second: with four, a
 * warm phone would be at 85 C before the first of them.
 */
enum { BOOT_STEP = 12, LAST_STEP = 16, COOL = 74, WARM = 68, TOO_HOT = 82 };
#define REST (LOOKS / 5)	/* looks between two steps up, 50 ms */

static const struct { int low, boot, top; } groups[3] = {	/* MHz, as in f62_cpufreq.c */
	{ 442, 1053, 1950 }, { 507, 1222, 2400 }, { 520, 1378, 2080 }
};
static int most[3];
static int step = BOOT_STEP;
static bool steering, deaf;	/* the driver is there and does as it is told; it is, but gave up */
static char allowed[40] = "-";	/* for the state file */

/* one line, "1950 2400 2080"; anything else, or nothing: S-Boot's speeds are the most */
static void read_most(void)
{
	char line[100], more;
	int m[3];
	FILE *f = fopen(MOST, "re");

	for (int g = 0; g < 3; g++)
		most[g] = groups[g].boot;
	if (!f)
		return;
	while (fgets(line, sizeof(line), f) && (line[0] == '#' || line[0] == '\n'))
		line[0] = 0;
	fclose(f);
	bool good = sscanf(line, "%d %d %d %c", &m[0], &m[1], &m[2], &more) == 3;
	for (int g = 0; g < 3; g++)
		good = good && m[g] >= groups[g].boot && m[g] <= groups[g].top;
	if (good)
		memcpy(most, m, sizeof(most));
	else
		say(MOST " makes no sense; nothing above S-Boot's speeds");
}

static int mhz(int group, int at)
{
	int boot = groups[group].boot;

	if (at <= BOOT_STEP)
		return boot + (most[group] - boot) * (BOOT_STEP - at) / BOOT_STEP;
	return boot - (boot - groups[group].low) * (at - BOOT_STEP) / (LAST_STEP - BOOT_STEP);
}

/* `full`: one of the PER_SECOND; false: only a look at the temperature in between */
static int next_step(int now, int t, bool full)
{
	static int average;	/* of about the last minute, in 1/1000 C */
	static int before;
	static int rest;	/* so many more looks at least before it gets faster again */

	if (t == NOTHING)
		return now > BOOT_STEP ? now : BOOT_STEP;
	int soon = before && t > before ? 2 * t - before : t;	/* if it goes on rising like that */
	before = t;
	if (full)
		average = average ? average + (t * 1000 - average) / (60 * PER_SECOND) : t * 1000;
	if (rest)
		rest--;
	bool fast = now < BOOT_STEP;
	if (!fast && !full)	/* S-Boot's speeds and less make the chip warm slowly */
		return now;
	/* from COOL at 55 C on average to WARM at 64 C */
	int hold = average < 55000 ? COOL : average > 64000 ? WARM : COOL - (average - 55000) * (COOL - WARM) / 9000;
	/* what it would take to slow down from here, and to speed up */
	int down = fast ? hold : SOFT, up = now <= BOOT_STEP ? hold - 4 : SOFT - 4;
	int last = fast ? BOOT_STEP : LAST_STEP;

	if (t >= TOO_HOT && fast)
		return BOOT_STEP;
	if (soon >= down) {
		now += 1 + (soon - down) / 3;
		rest = REST;
	} else if (t < up && !rest && now > 0) {
		now--;
		rest = REST;
	}
	return now > last ? last : now;
}

static void steer(int t, bool full)
{
	char text[40], gave_up = 'N';
	bool before = steering;
	int old = step;

	step = next_step(step, t, full);
	if (!full && step == old)
		return;
	/* always as long, so that a file in the driver's place holds no rest of the one before */
	snprintf(text, sizeof(text), "%7d %7d %7d\n", mhz(0, step) * 1000, mhz(1, step) * 1000, mhz(2, step) * 1000);
	steering = put(DRIVER "/limit_khz", text);
	if (steering && full) {
		int fd = open(DRIVER "/stopped", O_RDONLY | O_CLOEXEC);
		if (fd < 0 || read(fd, &gave_up, 1) != 1)
			gave_up = 'Y';
		if (fd >= 0)
			close(fd);
		deaf = gave_up == 'Y';
	}
	if (!steering)
		deaf = false;
	snprintf(allowed, sizeof(allowed), !steering ? "-" : deaf ? "stopped" : "%d/%d/%d", mhz(0, step), mhz(1, step), mhz(2, step));
	steering = steering && !deaf;
	if (steering && !before)
		say("the processor's speed follows the temperature, up to %d/%d/%d MHz", most[0], most[1], most[2]);
	else if (before && !steering)
		say("the processor's speed can no longer be set");
}

/* --- what is done about heat --- */

static void keep_on(unsigned cores)	/* every task there is; those that may not move stay */
{
	cpu_set_t set;
	DIR *procs = opendir(PROC);
	struct dirent *p, *t;
	char path[300];

	CPU_ZERO(&set);
	for (int i = 0; i < 8; i++)
		if (cores & 1u << i)
			CPU_SET(i, &set);
	while (procs && (p = readdir(procs))) {
		if (p->d_name[0] < '0' || p->d_name[0] > '9')
			continue;
		snprintf(path, sizeof(path), PROC "/%s/task", p->d_name);
		DIR *tasks = opendir(path);
		while (tasks && (t = readdir(tasks)))
			if (t->d_name[0] >= '0' && t->d_name[0] <= '9')
				sched_setaffinity(atoi(t->d_name), sizeof(set), &set);
		if (tasks)
			closedir(tasks);
	}
	if (procs)
		closedir(procs);
}

/*
 * The watchdog gets its short time before anything else: sync() waits for the storage,
 * however long that takes, and it must not be what the restart depends on. If there is
 * less left already, it stays at that.
 */
static void crash_out(int t)
{
	bool watchdog = armed();

	if (watchdog && wdt[WTCNT] > wdt[WTDAT] / 10)
		restart_in(3);
	say("%d C: restarting now", t);
	if (watchdog) {
		sync();
		wdt[WTCNT] = 1;
		sleep(1);
	}
	/* no reboot notifier runs for this one, so recovery comes next here too */
	put(SYSRQ, "b");
}

static void write_state(int t, const char *state, int max)
{
	char text[140];
	FILE *f;

	/* whole files, so that nobody reads half a one */
	if ((f = fopen(STATE "/.temp", "we"))) {
		fprintf(f, "%d\n", t);
		if (!fclose(f))
			rename(STATE "/.temp", STATE "/temp");
	}
	snprintf(text, sizeof(text), "temperature=%d state=%s highest=%d allowed=%s\n", t, state, max, allowed);
	if ((f = fopen(STATE "/.state", "we"))) {
		fputs(text, f);
		if (!fclose(f))
			rename(STATE "/.state", STATE "/state");
	}
}

static int highest = NOTHING;	/* since the start, for the state file */

static void guard_heat(int t, unsigned tick)
{
	static const char *const names[] = { "normal", "small-cores", "paused" };
	static int state, critical, last = NOTHING, written[3];
	const int soft = steering ? HARD : SOFT, hard = steering ? HARD + 5 : HARD;

	if (t == NOTHING) {	/* blind: stay cool without knowing */
		if (last != NOTHING || tick == 0)
			say("no temperature can be read; tasks stay on the small cores");
		last = t;
		if (state == 2)	/* nothing would ever end the pause */
			put(FREEZE, "0");
		if (state != 1 || tick % (10 * PER_SECOND) == 0)
			keep_on(SMALL_CORES);
		state = 1;
		return;
	}
	critical = t >= CRIT ? critical + 1 : 0;
	if (critical > PER_SECOND)
		crash_out(t);
	if (t >= hard && state != 2) {
		say("%d C: the session is paused until it is below %d C", t, CLEAR);
		put(FREEZE, "1");
		keep_on(SMALL_CORES);
		state = 2;
	} else if (t >= soft && state == 0) {
		say("%d C: tasks are kept on the small cores", t);
		keep_on(SMALL_CORES);
		state = 1;
	} else if (t < CLEAR && state != 0) {
		say("%d C: all cores again", t);
		keep_on(ALL_CORES);
		put(FREEZE, "0");
		state = 0;
	} else if (state != 0 && tick % (10 * PER_SECOND) == 0) {
		keep_on(SMALL_CORES);	/* new tasks follow their parents, but nothing shall escape */
	}
	last = t;
	/* a change of the state at once, the numbers once a second */
	if (state != written[0] || (tick % PER_SECOND == 0 && (t != written[1] || step != written[2] || tick % (30 * PER_SECOND) == 0))) {
		write_state(t, names[state], highest);
		written[0] = state;
		written[1] = t;
		written[2] = step;
	}
}

static void stop(int number)
{
	if (number == SIGHUP)
		reread = 1;
	else
		quit = 1;
}

static int run(void)
{
	bool pet = armed();
	uint32_t full = pet ? wdt[WTDAT] : 0;
	char list[120] = "";
	struct timespec next, time;
	unsigned tick = 0, look = 0;	/* look: which of the LOOKS, 0 is a full one */

	/* never swapped out, never waiting behind a busy program */
	if (mlockall(MCL_CURRENT | MCL_FUTURE))
		say("memory not locked: %s", strerror(errno));
	if (sched_setscheduler(0, SCHED_FIFO, &(struct sched_param){ .sched_priority = 10 }))
		say("no real-time priority: %s", strerror(errno));
	signal(SIGTERM, stop);
	signal(SIGINT, stop);
	signal(SIGHUP, stop);
	mkdir(STATE, 0755);

	if (pet)
		wdt[WTCNT] = full;
	else
		say("the watchdog is not the one uniLoader armed; leaving it alone");
	put(FREEZE, "0");	/* if the guard before this one died while it was paused */
	int t = hottest(list, sizeof(list));
	say("on; watchdog %s, sensors%s, hottest %d C", pet ? "reloaded every 5 s" : "off", list, t);

	clock_gettime(CLOCK_MONOTONIC, &next);
	while (!quit) {
		int now = hottest(NULL, 0);

		if (now > highest)
			highest = now;
		if (look == 0 && pet && tick % (5 * PER_SECOND) == 0) {
			if (!access(NOPET, F_OK)) {
				say(NOPET " is there: no more reloads, restart in 30 s");
				pet = false;
			} else {
				wdt[WTCNT] = full;
			}
		}
		if (reread) {
			reread = 0;
			read_most();
		}
		steer(now, look == 0);
		if (look == 0)
			guard_heat(now, tick++);
		look = steering ? (look + 1) % LOOKS : 0;
		next.tv_nsec += SECOND / PER_SECOND / (steering ? LOOKS : 1);
		while (next.tv_nsec >= 1000000000L) {
			next.tv_nsec -= 1000000000L;
			next.tv_sec++;
		}
		clock_gettime(CLOCK_MONOTONIC, &time);
		if (time.tv_sec > next.tv_sec + 1)	/* it was held up; it does not make up for that */
			next = time;
		while (clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL) == EINTR && !quit)
			;
	}
	if (pet)	/* the longest it can be given, about 82 s, to switch off or start this again */
		wdt[WTCNT] = 0xffff;
	put(FREEZE, "0");
	say("told to stop%s", pet ? "; the watchdog has its longest time" : "");
	return 0;
}

int main(int argc, char **argv)
{
	bool restart = argc == 3 && !strcmp(argv[1], "restart-in");
	bool look = argc == 2 && !strcmp(argv[1], "look");
	int seconds = restart ? atoi(argv[2]) : 0;

	if ((argc > 1 && !restart && !look) || (restart && (seconds < 1 || seconds > 80))) {
		fprintf(stderr, "zguard | zguard look | zguard restart-in <1-80 s>\n");
		return 2;
	}
	int fd = open(MEM, (look ? O_RDONLY : O_RDWR) | O_SYNC | O_CLOEXEC);
	if (fd < 0) {
		say(MEM ": %s", strerror(errno));
		return 1;
	}
	wdt = map(fd, WDT, !look);
	if (restart) {
		if (!armed()) {
			say("the watchdog is not running; no restart through it");
			return 1;
		}
		restart_in(seconds);
		say("the watchdog restarts the phone in %d s", seconds);
		return 0;
	}
	find_sensors(fd);
	if (look) {
		char list[120] = "";
		int t = hottest(list, sizeof(list));
		printf("watchdog %s, %u of %u; sensors%s; hottest %d C\n", armed() ? "on" : "off",
		       wdt ? wdt[WTCNT] : 0, wdt ? wdt[WTDAT] : 0, list, t);
		return 0;
	}
	return run();
}
