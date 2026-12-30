/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * Goes through the charging rules (kernel/battery/f62-charge-rules.h) on the PC, for
 * test-charge.sh:
 *
 *   - each limit, at the last value before it and the first one beyond it;
 *   - a simulated battery that is charged for days, in the cold, in the heat, by a weak
 *     cable, with a phone that uses much;
 *   - chance: everything the phone may report, in any order, a few million times. After
 *     each look `forbidden` says whether the answer breaks a promise. It is written apart
 *     from the rules, with the numbers themselves, so that a mistake there shows here.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "f62-charge-rules.h"

static int failed, checks;

static void check(int good, const char *what)
{
	checks++;
	failed += !good;
	printf("%s %s\n", good ? "  ok:" : "  FAIL:", what);
}

/* --- one look after the other, all well except for what a test changes --- */

static struct f62_rules r;
static struct f62_seen s;

static void begin(int end_mv, int most_in, int most_ma)
{
	memset(&r, 0, sizeof(r));
	r.end_mv = end_mv;
	r.most_in = most_in;
	r.most_ma = most_ma;
	r.why = F62_NO_CABLE;
	f62_begin(&r);
	s = (struct f62_seen){ .seconds = 10, .cable = 1, .offer_ma = 1500, .gauge = 1, .mv = 3900, .ma = 1200, .level = 600,
			       .warmth = 1, .battery = 250, .charger = 300 };
}

static enum f62_why look(void)
{
	f62_decide(&r, &s);
	return r.why;
}

static enum f62_why looks(int n)
{
	while (n--)
		look();
	return r.why;
}

/* `from` starts it, `over` ends it, and in between it stays as it was */
static int between(int *now, int from, int over, enum f62_why why)
{
	int up = from > over ? 1 : -1, good = 1;

	begin(4270, 1500, 1500);
	good &= look() == F62_CHARGES;
	*now = from - up;
	good &= look() == F62_CHARGES;
	*now = from;
	good &= look() == why;
	*now = over + up;
	good &= looks(5) == why;
	*now = over;
	good &= look() == F62_CHARGES;
	*now = from - up;
	good &= looks(5) == F62_CHARGES;
	begin(4270, 1500, 1500);	/* a start between the two: as if it had been beyond */
	*now = over + up;
	good &= look() == why;
	return good;
}

/* the same for a limit that only makes it slower */
static int slower(int *now, int from, int over, int less, int most)
{
	int up = from > over ? 1 : -1, good = 1;

	begin(4380, 1800, 2100);
	good &= look() == F62_CHARGES && r.ma == most;
	*now = from - up;
	good &= look() == F62_CHARGES && r.ma == most;
	*now = from;
	good &= look() == F62_CHARGES && r.ma == less;
	*now = over + up;
	good &= look() == F62_CHARGES && r.ma == less;
	*now = over;
	good &= look() == F62_CHARGES && r.ma == most;
	return good;
}

static void sensors(void)
{
	static const struct { const short *points; const char *name; } both[] = { { f62_battery_sensor, "battery" }, { f62_charger_sensor, "charger" } };
	char say[120];

	for (int i = 0; i < 2; i++) {
		const short *p = both[i].points;
		int t, last = 900, good = 1, known = 0;

		for (int k = 1; k < F62_SENSOR_POINTS - 1; k++)
			good &= f62_temperature(p, p[k], &t) && t == 900 - 50 * k;
		for (int adc = 0; adc < 4096; adc++)
			if (f62_temperature(p, adc, &t)) {
				known++;
				good &= adc > p[0] && adc < p[22] && t <= last && last - t <= 2 && t > -200 && t <= 900;
				last = t;
			}
		snprintf(say, sizeof(say), "%s sensor: right at each point of its table, even between them, nothing beyond", both[i].name);
		check(good && known == p[22] - p[0] - 1, say);
	}
}

static void limits(void)
{
	int good;

	begin(4270, 1500, 1500);
	check(look() == F62_CHARGES && r.in_ma == 1500 && r.ma == 1500 && r.mv == 4270 && !r.empty && !r.burning, "all well: it charges, with what the settings say");
	begin(9999, 9999, 9999);
	s.offer_ma = 3000;
	check(look() == F62_CHARGES && r.in_ma == 1800 && r.ma == 2100 && r.mv == 4380, "settings beyond Samsung's limits do not count: 1800 and 2100 mA, 4380 mV");
	begin(0, 1500, 1500);
	check(look() == F62_CHARGES && r.mv == 4000, "nor does an end voltage below what the chip knows");
	begin(4270, 1500, 1500);
	s.offer_ma = 475;
	check(look() == F62_CHARGES && r.in_ma == 475 && r.ma == 550, "a computer's port: 475 mA from it");

	check(between(&s.battery, 500, 480, F62_IS_HOT), "battery: stops at 50.0 °C, goes on at 48.0");
	check(between(&s.battery, 0, 20, F62_IS_COLD), "battery: stops at 0.0 °C, goes on at 2.0");
	check(between(&s.charger, 650, 600, F62_IS_HOT), "charger: stops at 65.0 °C, goes on at 60.0");
	check(slower(&s.battery, 150, 170, 1750, 2100), "battery: at most 1750 mA from 15.0 °C down, until 17.0");
	begin(4380, 1800, 2100);
	s.battery = 51;
	good = look() == F62_CHARGES && r.ma == 680;	/* a start counts as beyond */
	s.battery = 70;
	good &= look() == F62_CHARGES && r.ma == 1750;
	s.battery = 51;
	good &= look() == F62_CHARGES && r.ma == 1750;
	s.battery = 50;
	good &= look() == F62_CHARGES && r.ma == 680;
	s.battery = 69;
	good &= look() == F62_CHARGES && r.ma == 680;
	check(good, "battery: at most 680 mA from 5.0 °C down, until 7.0");
	check(slower(&s.charger, 490, 470, 1000, 2100), "charger: at most 1000 mA from 49.0 °C up, until 47.0");

	begin(4270, 1500, 1500);
	s.mv = 3999;
	good = look() == F62_CHARGES && r.mv == 4270;
	s.battery = 419;
	good &= look() == F62_CHARGES && r.mv == 4270;
	s.battery = 420;
	good &= looks(5) == F62_CHARGES && r.mv == 4150;
	s.mv = 4140;
	good &= looks(5) == F62_CHARGES && r.mv == 4150;
	s.battery = 401;
	good &= looks(5) == F62_CHARGES && r.mv == 4150;
	s.battery = 400;
	good &= looks(5) == F62_CHARGES && r.mv == 4270;
	check(good, "warm, from 42.0 °C to 40.0: on to 4150 mV if it began below 4000");
	s.battery = 420;
	good = look() == F62_FULL && r.mv == 4150;
	s.mv = 4000;
	good &= looks(9) == F62_FULL;
	s.mv = 3999;
	good &= looks(2) == F62_FULL && look() == F62_CHARGES;
	s.mv = 4100;
	good &= looks(9) == F62_CHARGES;
	check(good, "and it stops if it gets warm above that, until it is below 4000 mV");
	s.battery = 400;
	check(looks(2) == F62_CHARGES && r.mv == 4270, "back to normal once it is no longer warm");
	begin(4270, 1500, 1500);
	s.battery = 430;
	s.mv = 4100;
	good = look() == F62_FULL;
	s.cable = 0;
	good &= look() == F62_NO_CABLE;
	s.cable = 1;
	good &= look() == F62_FULL;
	check(good, "plugged in while warm and above 4000 mV: it waits");

	begin(4270, 1500, 1500);
	s.mv = 3000;
	good = look() == F62_CHARGES && r.ma == 1500;
	s.mv = 2999;
	good &= look() == F62_CHARGES && r.ma == 500;
	check(good, "a battery below 3000 mV gets at most 500 mA");

	begin(4270, 1500, 1500);
	look();
	s.gauge = 0;
	good = look() == F62_BLIND;
	s.gauge = 1;
	good &= look() == F62_CHARGES;
	s.warmth = 0;
	good &= look() == F62_BLIND;
	s.warmth = 1;
	good &= look() == F62_CHARGES;
	check(good, "nothing goes in while the battery or its temperature cannot be read");
	s.not_5v = 1;
	good = look() == F62_NOT_5V && r.in_ma == 475;
	s.not_5v = 0;
	check(good && look() == F62_CHARGES && r.in_ma == 1500, "nor with more than 5 V on the cable");
	s.cable = 0;
	check(look() == F62_NO_CABLE, "nor without a cable");
}

static void fullness(void)
{
	int good;

	begin(4270, 1500, 1500);
	look();
	s.mv = 4265;
	s.level = 890;
	s.ma = 349;
	good = looks(9) == F62_CHARGES;		/* little goes in because the cable gives little */
	s.holds = 1;
	s.ma = 350;
	good &= looks(9) == F62_CHARGES;
	s.ma = 349;
	good &= looks(2) == F62_CHARGES && look() == F62_FULL;
	check(good, "full: at the end voltage less than 350 mA go in, three looks in a row");
	s.ma = -5;
	s.holds = 0;
	s.mv = 4100;
	s.level = 861;
	good = looks(99) == F62_FULL;
	s.level = 860;
	good &= looks(2) == F62_FULL && look() == F62_CHARGES;
	check(good, "it charges again when it has lost 3 %");
	begin(4270, 1500, 1500);
	s.done = 1;
	s.ma = 0;
	s.level = 890;
	s.mv = 4169;
	good = looks(9) == F62_CHARGES;
	s.mv = 4170;
	good &= looks(3) == F62_FULL;
	s.done = 0;
	s.mv = 4069;
	good &= looks(3) == F62_CHARGES;
	check(good, "a chip that says it is done is believed close to the end voltage only");
	begin(4270, 1500, 1500);
	s.mv = 4265;
	s.holds = 1;
	s.ma = -200;
	check(looks(9) == F62_CHARGES, "the phone uses more than the cable gives: that is not full");
	begin(4270, 1500, 1500);
	s.mv = 4290;
	good = looks(9) == F62_CHARGES;
	s.mv = 4291;
	good &= looks(3) == F62_FULL;
	check(good, "charged higher by something else: that is full too");

	begin(4270, 1500, 1500);
	s.ma = 1500;
	good = looks(2016) == F62_CHARGES;	/* 8400 mAh */
	good &= look() == F62_NEVER_FULL;
	s.ma = -1500;
	good &= looks(3000) == F62_NEVER_FULL;
	s.cable = 0;
	look();
	s.cable = 1;
	good &= look() == F62_CHARGES;
	check(good, "8400 mAh went in and it is not full: stops until the cable is plugged in anew");
	begin(4270, 1500, 1500);
	good = 1;
	for (int i = 0; i < 50000; i++) {	/* six days */
		s.ma = i % 100 < 50 ? 400 : -400;
		good &= look() == F62_CHARGES;
	}
	check(good, "in and out in turns for days is not too much");
}

static void cable(void)
{
	int good = 1, i;

	begin(4270, 1500, 1500);
	look();
	s.sags = 1;
	for (i = 1400; i >= 300; i -= 100)
		good &= look() == F62_CHARGES && r.in_ma == i;
	good &= looks(9) == F62_CHARGES && r.in_ma == 300;
	s.sags = 0;
	good &= looks(9) == F62_CHARGES && r.in_ma == 300;
	s.cable = 0;
	look();
	s.cable = 1;
	good &= look() == F62_CHARGES && r.in_ma == 1500;
	check(good, "a cable that gives less than it says: 100 mA less with each look, not below 300, until it is out");
	begin(4270, 1500, 1500);
	s.offer_ma = 475;
	look();
	s.sags = 1;
	good = look() == F62_CHARGES && r.in_ma == 375;
	s.sags = 0;
	s.offer_ma = 1500;	/* only now the chip knows what it is */
	good &= looks(3) == F62_CHARGES && r.in_ma == 375;
	check(good, "the same for a computer's");
}

static void shutdown_rules(void)
{
	int good;

	begin(4270, 1500, 1500);
	s.cable = 0;
	s.ma = -500;
	s.mv = 3301;
	good = (looks(9), !r.empty);
	s.mv = 3300;
	good &= (looks(2), !r.empty) && (look(), r.empty);
	s.mv = 3301;
	good &= (look(), !r.empty);
	check(good, "empty: 3300 mV without a cable, three looks in a row");
	s.cable = 1;
	s.mv = 3001;
	good = (looks(9), !r.empty);
	s.mv = 3000;
	good &= (looks(2), !r.empty) && (look(), r.empty);
	check(good, "with one that gives too little: 3000 mV");
	s.mv = 2600;
	s.ma = 0;
	check((looks(9), !r.empty) && r.why == F62_CHARGES && r.ma == 500, "one that gives enough brings back even a battery of 2600 mV");
	s.cable = 0;
	looks(3);
	s.gauge = 0;
	check((looks(9), !r.empty), "a gauge that cannot be read is not an empty battery");
	begin(4270, 1500, 1500);
	s.battery = 599;
	good = (looks(9), !r.burning);
	s.battery = 600;
	good &= (looks(2), !r.burning) && (look(), r.burning);
	s.warmth = 0;
	good &= (look(), !r.burning);
	check(good, "60.0 °C, three looks in a row: the phone has to go off");
}

/* --- a battery of 7000 mAh --- */

static struct { double mah, load_w, air, warm, charger; int cable_ma; } b;

static double rest_mv(double part)	/* the voltage of a rested 4.4 V cell */
{
	static const double at[] = { 3300, 3640, 3700, 3745, 3780, 3830, 3900, 3990, 4090, 4210, 4390 };
	int i = part >= 1 ? 9 : (int)(part * 10);

	if (part < 0)
		return 3300 + 30000 * part;
	return at[i] + (at[i + 1] - at[i]) * (part * 10 - i);
}

/* what the chip lets in with the limits of the last look, and what that does in 10 s */
static double step(void)
{
	double rest = rest_mv(b.mah / 7000), ma, need = b.load_w / (rest / 1000) * 1000, give = 0;
	double cable = r.in_ma < b.cable_ma ? r.in_ma : b.cable_ma;

	s.sags = s.cable && r.in_ma > b.cable_ma;
	if (s.cable)
		give = cable * 5000 * 0.9 / rest;
	ma = give - need;
	if (ma > 0 && r.why != F62_CHARGES)
		ma = 0;
	if (ma > r.ma)
		ma = r.ma;
	s.holds = s.done = 0;
	if (ma > 0 && rest + ma * 0.1 > r.mv) {
		ma = (r.mv - rest) / 0.1;
		if (ma < 0)
			ma = 0;
		s.holds = 1;
	}
	b.mah += ma * 10 / 3600;
	b.warm += (b.air + (ma > 0 ? ma / 250 : -ma / 400) + b.load_w * 1.5 - b.warm) / 200;
	b.charger = b.warm + (s.cable ? cable * 0.004 : 0);
	s.mv = rest + ma * 0.1;
	s.ma = ma;
	s.level = b.mah / 7;
	s.battery = b.warm * 10;
	s.charger = b.charger * 10;
	return ma;
}

struct day { double full_h, most_mv, most_warm, most_ma, last_level; int starts; };

static struct day days(double hours, double level, double air, double load_w, int cable_ma, int offer_ma)
{
	struct day d = { -1, 0, -99, 0, 0, 0 };
	int was = 0;

	begin(4270, 1500, 1500);
	b.mah = 70 * level;
	b.warm = b.air = air;
	b.load_w = load_w;
	b.cable_ma = cable_ma;
	s.offer_ma = offer_ma;
	s.cable = offer_ma > 0;
	for (long i = 0; i < hours * 360 && !r.empty; i++) {
		double ma = step();
		int now = look() == F62_CHARGES;

		d.starts += now && !was;
		was = now;
		if (d.full_h < 0 && r.why == F62_FULL)
			d.full_h = i / 360.0;
		if (s.mv > d.most_mv)
			d.most_mv = s.mv;
		if (b.warm > d.most_warm)
			d.most_warm = b.warm;
		if (ma > d.most_ma)
			d.most_ma = ma;
	}
	d.last_level = b.mah / 70;
	return d;
}

static void battery(void)
{
	struct day d = days(72, 5, 25, 0.5, 1800, 1500);
	char say[200];

	snprintf(say, sizeof(say), "from 5 %% with a charger: full after %.1f h, at most %.0f mV, %.0f mA and %.0f °C; %d starts in three days, then %.0f %%",
		 d.full_h, d.most_mv, d.most_ma, d.most_warm, d.starts, d.last_level);
	check(d.full_h > 3 && d.full_h < 7 && d.most_mv <= 4270 && d.most_ma <= 1500 && d.starts <= 3 && d.last_level > 84, say);
	d = days(72, 5, 25, 0.4, 500, 475);
	snprintf(say, sizeof(say), "with a computer's port: full after %.1f h, %d starts in three days, then %.0f %%", d.full_h, d.starts, d.last_level);
	check(d.full_h > 10 && d.full_h < 30 && d.most_mv <= 4270 && d.starts <= 3 && d.last_level > 84, say);
	d = days(72, 50, 25, 3.0, 500, 475);
	snprintf(say, sizeof(say), "a phone that uses more than that port gives: never full, switched off at %d mV", s.mv);
	check(d.full_h < 0 && r.empty && s.mv <= 3000 && s.mv > 2900, say);
	d = days(72, 50, 25, 1.0, 0, 0);
	snprintf(say, sizeof(say), "without a cable: switched off at %d mV and %.0f %%", s.mv, d.last_level);
	check(r.empty && s.mv <= 3300 && s.mv > 3250 && d.starts == 0, say);
	d = days(24, 5, 25, 0.5, 700, 1500);
	snprintf(say, sizeof(say), "a cable that says 1500 mA and gives 700: %d mA are taken, full after %.1f h", r.in_ma, d.full_h);
	check(r.in_ma == 700 && d.full_h > 6 && d.full_h < 16, say);
	d = days(24, 30, 39, 0.5, 1800, 1500);
	snprintf(say, sizeof(say), "at 39 °C outside: at most %.0f mV and %.1f °C, then %.0f %%", d.most_mv, d.most_warm, d.last_level);
	check(d.most_mv <= 4270 && d.most_warm < 50, say);
	d = days(24, 90, 43, 0.5, 1800, 1500);
	snprintf(say, sizeof(say), "at 43 °C outside with 90 %%: %d starts, nothing goes in", d.starts);
	check(d.starts == 0 && d.most_ma <= 0, say);
	d = days(24, 30, -5, 0.1, 1800, 1500);
	snprintf(say, sizeof(say), "at -5 °C outside: %d starts", d.starts);
	check(d.starts == 0 && d.most_ma <= 0, say);
	d = days(24, 30, 2, 0.1, 1800, 1500);
	snprintf(say, sizeof(say), "at 2 °C outside: at most %.0f mA", d.most_ma);
	check(d.most_ma > 100 && d.most_ma <= 680, say);
}

/* --- chance --- */

static struct { int hot, charger_hot, cold, warm, stuck, low, burn; long long in; } know;

/* What the answer must never be, whatever happened before. NULL if it is fine. */
static const char *forbidden(void)
{
	int charges = r.why == F62_CHARGES;

	if (s.warmth) {
		know.hot = s.battery >= 500 || (know.hot && s.battery > 480);
		know.cold = s.battery <= 0 || (know.cold && s.battery < 20);
		know.warm = s.battery >= 420 || (know.warm && s.battery > 400);
		know.charger_hot = s.charger >= 650 || (know.charger_hot && s.charger > 600);
	}
	if (!s.cable)
		know.stuck = 0;
	know.in = !s.cable || r.full ? 0 : know.in + (s.gauge ? (long long)s.ma * s.seconds : 0);
	if (know.in < 0)
		know.in = 0;
	know.low = s.gauge && ((!s.cable && s.mv <= 3300) || (s.cable && s.ma < 0 && s.mv <= 3000)) ? know.low + 1 : 0;
	know.burn = s.warmth && s.battery >= 600 ? know.burn + 1 : 0;
	if (r.why == F62_NEVER_FULL)
		know.stuck = 1;

	if (charges && !s.cable)
		return "charges without a cable";
	if (charges && (!s.gauge || !s.warmth))
		return "charges without knowing how the battery is";
	if (charges && s.not_5v)
		return "charges from more than 5 V";
	if (charges && know.hot)
		return "charges a hot battery";
	if (charges && know.cold)
		return "charges a cold battery";
	if (charges && know.charger_hot)
		return "charges with a hot charger";
	if (charges && (know.stuck || know.in > 8400 * 3600))
		return "charges although too much went in";
	if (charges && s.mv < 3000 && r.ma > 500)
		return "too much into a nearly dead battery";
	if (r.mv > r.end_mv || r.mv > 4380 || (know.warm && r.mv > 4150))
		return "end voltage too high";
	if (r.mv < 4000)
		return "end voltage below what the chip knows";
	if (r.in_ma > s.offer_ma || r.in_ma > 1800 || r.in_ma > r.most_in)
		return "takes more than the cable offers";
	if (r.in_ma < 100 || r.ma < 100)
		return "a limit below what the chip knows";
	if (r.ma > 2100 || r.ma > r.most_ma || (s.offer_ma <= 475 && r.ma > 550))
		return "too much into the battery";
	if (s.warmth && ((s.battery <= 150 && r.ma > 1750) || (s.battery <= 50 && r.ma > 680) || (s.charger >= 490 && r.ma > 1000)))
		return "too much for this temperature";
	if (r.empty != (know.low >= 3) || r.burning != (know.burn >= 3))
		return "switches off without a reason, or does not when there is one";
	return NULL;
}

static int one_of(int n, const int *v)
{
	return v[rand() % n];
}

#define ONE_OF(...) one_of(sizeof((int[]){ __VA_ARGS__ }) / sizeof(int), (int[]){ __VA_ARGS__ })

static void chance(long times)
{
	long i, charged = 0, reasons[F62_FULL + 1] = { 0 };
	int flood = 0;	/* some of the time a lot goes in and the cable stays */
	const char *why = NULL;
	char say[200];

	srand(62);
	for (i = 0; i < times && !why; i++) {
		if (i % 5000 == 0) {
			begin(ONE_OF(4000, 4100, 4200, 4270, 4380), ONE_OF(100, 500, 1500, 1800), ONE_OF(100, 500, 1500, 2100));
			memset(&know, 0, sizeof(know));
			know.hot = know.cold = know.warm = know.charger_hot = 1;
			flood = rand() % 4 == 0;
		}
		/* most looks change little, some everything */
		if (rand() % 40 == 0)
			s.cable = flood || rand() % 6 != 0;
		if (rand() % 40 == 0)
			s.offer_ma = ONE_OF(475, 475, 1000, 1500, 1500, 3000);
		s.gauge = rand() % 50 != 0;
		s.warmth = rand() % 50 != 0;
		s.not_5v = rand() % 100 == 0;
		s.sags = rand() % 60 == 0;
		s.seconds = rand() % 200 == 0 ? rand() % 5000 : 10;
		s.battery += rand() % 41 - 20 + (s.battery < 250 ? 1 : -1);
		if (rand() % 100 == 0)
			s.battery = ONE_OF(-200, -1, 0, 1, 19, 20, 49, 50, 51, 149, 150, 151, 399, 400, 401, 419, 420, 421, 479, 480, 481, 499, 500, 501, 600, 900);
		s.charger += rand() % 41 - 20 + (s.charger < 400 ? 1 : -1);
		if (rand() % 100 == 0)
			s.charger = ONE_OF(-200, 300, 469, 470, 471, 489, 490, 491, 599, 600, 601, 649, 650, 651, 900);
		s.mv += rand() % 61 - 30 + (s.mv < 4000 ? 1 : -1);
		if (rand() % 100 == 0)
			s.mv = ONE_OF(2500, 2999, 3000, 3001, 3299, 3300, 3301, 3999, 4000, 4001, 4149, 4150, 4170, 4270, 4380, 4500);
		s.ma = flood ? ONE_OF(-200, 100, 1400, 2100) : ONE_OF(-3000, -200, -1, 0, 1, 100, 349, 350, 1400, 2100);
		s.level = s.mv < 3300 ? 0 : s.mv > 4400 ? 1000 : (s.mv - 3300) * 10 / 11;
		s.holds = rand() % 2;
		s.done = rand() % 10 == 0;
		look();
		charged += r.why == F62_CHARGES;
		reasons[r.why]++;
		why = forbidden();
	}
	snprintf(say, sizeof(say), "%ld looks at anything at all: %ld %% charging, and never against a promise%s%s", i, charged * 100 / i, why ? ": " : "", why ? why : "");
	check(!why, say);
	snprintf(say, sizeof(say), "each reason came up often enough to mean something:");
	for (i = 0; i <= F62_FULL; i++)
		snprintf(say + strlen(say), sizeof(say) - strlen(say), " %ld", reasons[i]);
	for (i = 0; i <= F62_FULL && reasons[i] > times / 5000; i++)
		;
	check(i > F62_FULL, say);
}

int main(int argc, char **argv)
{
	sensors();
	limits();
	fullness();
	cable();
	shutdown_rules();
	battery();
	chance(argc > 1 ? atol(argv[1]) : 5000000);
	printf("%s (%d checks)\n", failed ? "RULES_FAILED" : "RULES_OK", checks);
	return failed != 0;
}
