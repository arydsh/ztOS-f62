/* SPDX-License-Identifier: GPL-3.0-or-later */
/*
 * For on-phone-speed.py: work whose result is known, and the voltages of the cores.
 *
 *   aarch64-linux-gnu-gcc -static -s -O2 -ftree-vectorize -o speed-probe speed-probe.c -lm -lpthread
 *
 *   speed-probe sum                       what one round of the work gives; every ARM processor
 *                                         has to come to the same
 *   speed-probe work <cores> <ms> <sum> [<C> [<file>]]
 *                                         rounds of it on all these cores at once ("67"): how
 *                                         many a second on each, and whether a sum was wrong.
 *                                         With <C> it stops as soon as the chip is that warm,
 *                                         and says how warm it was before and at the most, and
 *                                         after how many ms it stopped for that (0: it did not).
 *                                         <file>: every sensor, every 2 ms, for the first half
 *                                         minute, and a second longer than the work
 *   speed-probe volts                     what the power chip's first eight supplies are set
 *                                         to, in uV; the cores' are among them
 *   speed-probe table                     the firmware's own: group of cores (2 small, 3 middle,
 *                                         4 big), kHz, uV
 *
 * "volts" asks the power chip through the phone's power firmware, as Samsung's regulator
 * driver and zpower.sh do. It can only send the message that reads a register.
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

/* --- the work: multiplying matrices, sorting, and going through memory --- */

enum { N = 48, SORT = 1024, WORDS = 1 << 16 };
struct space { double a[N][N], b[N][N], c[N][N]; uint32_t list[SORT]; uint64_t far[WORDS]; };

static uint64_t mix(uint64_t h, uint64_t v)
{
	h = (h ^ v) * 0x9e3779b97f4a7c15ULL;
	return h ^ h >> 29;
}

static uint64_t one_round(struct space *s)
{
	uint64_t h = 1, x = 88172645463325252ULL;

	for (int i = 0; i < N; i++)
		for (int j = 0; j < N; j++) {
			s->a[i][j] = 1 + (i * 31 + j * 17) % 97 / 97.0;
			s->b[i][j] = 1 - (i * 13 + j * 29) % 89 / 89.0;
			s->c[i][j] = 0;
		}
	for (int i = 0; i < N; i++)
		for (int k = 0; k < N; k++)
			for (int j = 0; j < N; j++)
				s->c[i][j] = fma(s->a[i][k], s->b[k][j], s->c[i][j]);
	for (int i = 0; i < N; i++)
		for (int j = 0; j < N; j++) {
			uint64_t bits;
			memcpy(&bits, &s->c[i][j], 8);
			h = mix(h, bits);
		}
	for (int i = 0; i < SORT; i++) {
		x ^= x << 13, x ^= x >> 7, x ^= x << 17;
		s->list[i] = x;
	}
	for (int gap = SORT / 2; gap; gap /= 2)
		for (int i = gap; i < SORT; i++) {
			uint32_t v = s->list[i];
			int j = i;
			for (; j >= gap && s->list[j - gap] > v; j -= gap)
				s->list[j] = s->list[j - gap];
			s->list[j] = v;
		}
	for (int i = 0; i < SORT; i++)
		h = mix(h, s->list[i]);
	for (int i = 0; i < WORDS; i++)
		s->far[i] = x + i * 0x9e3779b9ULL;
	for (int i = 0, at = 0; i < WORDS / 4; i++, at = (at + 40503) % WORDS)
		h = mix(h, s->far[at]);
	return h;
}

/* the sensors, read as the heat guard reads them */
#define main zguard_main
#include "../ztos/zguard.c"
#undef main

enum { EVERY = 2, SAMPLES = 16000 };	/* ms; half a minute */
static struct { double ms; int n; signed char t[17]; } seen[SAMPLES];
static volatile int enough;	/* it is too warm to go on */

static int take(int i, double ms)
{
	seen[i].ms = ms;
	seen[i].n = 0;
	for (int b = 0; b < n_blocks; b++)
		for (int k = 0; k < blocks[b].n; k++)
			seen[i].t[seen[i].n++] = celsius(&blocks[b], &blocks[b].s[k]);
	return hottest(NULL, 0);
}

struct worker { pthread_t thread; int core; double seconds; uint64_t sum; long rounds, wrong; double rate; };

static double now(void)
{
	struct timespec t;

	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec / 1e9;
}

static void *work(void *arg)
{
	struct worker *w = arg;
	struct space *s = malloc(sizeof(*s));
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(w->core, &set);
	if (!s || sched_setaffinity(0, sizeof(set), &set)) {
		w->wrong = -1;
		return NULL;
	}
	double begin = now(), t = begin;
	for (; t < begin + w->seconds && !enough; t = now(), w->rounds++)
		w->wrong += one_round(s) != w->sum;
	w->rate = w->rounds ? w->rounds / (t - begin) : 0;
	free(s);
	return NULL;
}

/* nothing it could wait for: the work must not keep it from looking */
static double watch(double ms, int most, int *highest, const char *file)
{
	struct timespec next;
	double begin = now(), end = ms, stopped = 0;
	int n = 0, last = 0;

	sched_setscheduler(0, SCHED_FIFO, &(struct sched_param){ .sched_priority = 5 });
	clock_gettime(CLOCK_MONOTONIC, &next);
	for (double t; (t = (now() - begin) * 1000) < end + (file ? 1000 : 0); last = n < SAMPLES - 1 ? ++n : n) {
		int hot = take(last, t);
		if (hot > *highest)
			*highest = hot;
		if ((hot >= most || hot == NOTHING) && t < end)
			enough = 1, end = t, stopped = t < 1 ? 1 : t;
		next.tv_nsec += EVERY * 1000000;
		if (next.tv_nsec >= 1000000000)
			next.tv_nsec -= 1000000000, next.tv_sec++;
		clock_nanosleep(CLOCK_MONOTONIC, TIMER_ABSTIME, &next, NULL);
	}
	FILE *f = file ? fopen(file, "w") : NULL;
	for (int i = 0; f && i < n; i++) {
		fprintf(f, "%.1f", seen[i].ms);
		for (int k = 0; k < seen[i].n; k++)
			fprintf(f, " %d", seen[i].t[k]);
		fputc('\n', f);
	}
	if (f)
		fclose(f);
	return stopped;
}

static int work_on(const char *cores, int ms, uint64_t sum, int most, const char *file)
{
	struct worker w[8] = {};
	int n = 0, bad = 0, before = NOTHING;

	if (most) {
		int fd = open(MEM, O_RDONLY | O_SYNC | O_CLOEXEC);
		if (fd >= 0)
			find_sensors(fd);
		before = hottest(NULL, 0);
		if (before == NOTHING)
			return fprintf(stderr, "no sensor can be read\n"), 3;
	}
	for (; cores[n] && n < 8; n++) {
		w[n] = (struct worker){ .core = cores[n] - '0', .seconds = ms / 1000.0, .sum = sum };
		if (w[n].core < 0 || w[n].core > 7 || pthread_create(&w[n].thread, NULL, work, &w[n]))
			return 2;
	}
	int highest = before;
	double stopped = most ? watch(ms, most, &highest, file) : 0;
	for (int i = 0; i < n; i++) {
		pthread_join(w[i].thread, NULL);
		printf("%d %.1f %ld\n", w[i].core, w[i].rate, w[i].wrong);
		bad |= w[i].wrong != 0;
	}
	if (most)
		printf("heat %d %d %.0f\n", before, highest, stopped);
	return bad;
}

/* --- the power chip, through channel 2 of the power firmware; see zpower.sh --- */

enum { FIRST = 0x3000, SIZE = 0x30000, TABLE = 0x7000, CHANNEL = 2 };
static volatile uint32_t *sram, *box;

static uint32_t *check(uint32_t offset)
{
	if (offset < FIRST || offset > SIZE - 4 || offset & 3) {
		fprintf(stderr, "0x%x is not in the firmware's memory\n", offset);
		exit(1);
	}
	return (uint32_t *)&sram[offset / 4];
}
#define AT(offset) (*(volatile uint32_t *)check(offset))

static int map_firmware(int writable)
{
	int fd = open("/dev/mem", (writable ? O_RDWR : O_RDONLY) | O_SYNC), how = PROT_READ | (writable ? PROT_WRITE : 0);
	const char *place = getenv("PROBE_PLACE");	/* the emulated phone has it elsewhere */
	unsigned long m = place ? strtoul(place, NULL, 0) : 0x02039000, b = place ? m + 0x40000 : 0x15900000;

	sram = mmap(NULL, SIZE, how, MAP_SHARED, fd, m);
	box = mmap(NULL, 4096, how, MAP_SHARED, fd, b);
	if (sram != MAP_FAILED && box != MAP_FAILED)
		return 0;
	perror("/dev/mem");
	return 1;
}

static int table(void)
{
	if (map_firmware(0))
		return 1;
	for (uint32_t d = 2; d <= 4; d++) {
		uint32_t h = 0x29000 + 24 * d, n = AT(h) >> 8 & 255, at = 0x29000 + (AT(h + 20) & 0xffff);
		for (uint32_t i = 0; i < n && i < 32; i++)
			printf("%u %u %u\n", d, AT(at + 8 * i), AT(at + 8 * i + 4));
	}
	return 0;
}

static int volts(void)
{
	static const struct { const char *name; int reg; } supplies[] = {	/* s2mps19-regulator.h */
		{ "BUCK1M", 0x1e }, { "BUCK2M", 0x21 }, { "BUCK3M", 0x24 }, { "BUCK4M", 0x27 },
		{ "BUCK5M", 0x2a }, { "BUCK6M", 0x2d }, { "BUCK7M", 0x2f }, { "BUCK8M", 0x31 },
	};
	if (map_firmware(1))
		return 1;
	uint32_t table = AT(TABLE + 8), n = AT(TABLE + 24), e = 0;
	for (uint32_t i = 0; i < n && n < 32; i++)
		if (AT(table + 72 * i) == CHANNEL)
			e = table + 72 * i;
	if (!e)
		return fprintf(stderr, "no channel %d\n", CHANNEL), 1;
	/* what the firmware receives we send */
	uint32_t out_rear = AT(e + 16), out_front = AT(e + 20), out = AT(e + 24), in_rear = AT(e + 40), in_front = AT(e + 44), in = AT(e + 48);
	uint32_t len = AT(e + 52), size = AT(e + 56), seq = time(NULL) % 63;
	if (len < 2 || len > 256 || size < 16 || size > 256 || size % 4 || AT(out_front) >= len || AT(in_rear) >= len)
		return fprintf(stderr, "the queue cannot be right\n"), 1;
	for (unsigned s = 0; s < sizeof(supplies) / sizeof(*supplies); s++) {
		uint32_t f = AT(out_front), next = (f + 1) % len, got = 0, answer = 0;

		if (AT(out_rear) == next)
			return fprintf(stderr, "the queue is full\n"), 1;
		seq = seq % 63 + 1;
		AT(out + size * f) = seq << 16 | 1 << 8 | supplies[s].reg;
		AT(out + size * f + 4) = 0;	/* function 0: read */
		AT(out + size * f + 8) = 0;
		AT(out + size * f + 12) = 0;
		__sync_synchronize();
		AT(out_front) = next;
		box[0x08 / 4] = 1u << (16 + CHANNEL);
		for (int wait = 0; wait < 200 && !got; wait++) {
			usleep(500);
			while (AT(in_rear) != AT(in_front)) {
				uint32_t r = AT(in_rear);
				if ((AT(in + size * r) >> 16 & 63) == seq)
					got = 1, answer = AT(in + size * r + 4);
				AT(in_rear) = (r + 1) % len;
			}
		}
		box[0x20 / 4] = 1u << CHANNEL;
		if (!got || answer >> 24)
			return fprintf(stderr, "%s: %s\n", supplies[s].name, got ? "the firmware reports an error" : "no answer"), 1;
		printf("%s %u\n", supplies[s].name, 300000 + (answer >> 8 & 255) * 6250);
	}
	return 0;
}

int main(int argc, char **argv)
{
	if (argc == 2 && !strcmp(argv[1], "sum")) {
		static struct space s;
		printf("%016llx\n", (unsigned long long)one_round(&s));
		return 0;
	}
	if (argc >= 5 && argc <= 7 && !strcmp(argv[1], "work"))
		return work_on(argv[2], atoi(argv[3]), strtoull(argv[4], NULL, 16), argc > 5 ? atoi(argv[5]) : 0, argc > 6 ? argv[6] : NULL);
	if (argc == 2 && !strcmp(argv[1], "volts"))
		return volts();
	if (argc == 2 && !strcmp(argv[1], "table"))
		return table();
	fprintf(stderr, "speed-probe sum | work <cores> <ms> <sum> [<C> [<file>]] | volts | table\n");
	return 2;
}
