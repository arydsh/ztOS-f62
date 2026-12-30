/* SPDX-License-Identifier: GPL-2.0-only */
/*
 * When the Galaxy F62's battery may be charged, and how fast. Only the decisions: no
 * register, no clock and nothing of the kernel is used here, so that tests/charge-rules.c
 * can go through all of them on the PC. f62_battery.c does the rest.
 *
 * The limits marked S are Samsung's for this phone, read from the live device tree of an
 * SM-E625F on 29 December 2026 (its battery node). Never the S10's: that battery is half
 * as big. The others are this port's, and stricter. How they are used follows Samsung's
 * sec_battery.c (LineageOS android_kernel_samsung_exynos9820, a412cfa) and the charger
 * driver of the Galaxy S10 port, by x13alx with Claude (github.com/x13alx/ztOS-beyond1lte,
 * f7c94c8), without their fast charging at 9 V.
 *
 * Temperatures are in 0.1 °C, the level of the battery in 0.1 %.
 */
#ifndef F62_CHARGE_RULES_H
#define F62_CHARGE_RULES_H

/* what the settings may ask for */
#define F62_END_LEAST		4000	/* mV; the chip knows nothing lower */
#define F62_END_MOST		4380	/* S, for a new battery; 4270 after 1000 charges */
#define F62_IN_MOST		1800	/* mA from the cable. S, a charger at 5 V */
#define F62_MA_MOST		2100	/* mA into the battery. S, the same */

#define F62_IN_LEAST		300	/* S: no lower for a cable that gives too little */
#define F62_IN_USB		475	/* S: a computer, or nothing known about the other end */
#define F62_MA_USB		550	/* S */
#define F62_IN_STEP		100	/* S */

#define F62_HOT			500	/* S: no charging from here on ... */
#define F62_HOT_OVER		480	/* S: ... until it is down to this */
#define F62_WARM		420	/* S: only up to F62_WARM_END, and only from below F62_WARM_AGAIN */
#define F62_WARM_OVER		400	/* S */
#define F62_WARM_END		4150	/* S */
#define F62_WARM_AGAIN		4000	/* S */
#define F62_COOL		150	/* S: slower */
#define F62_COOL_OVER		170	/* S */
#define F62_COOL_MA		1750	/* S */
#define F62_CHILLY		50	/* S: much slower */
#define F62_CHILLY_OVER		70	/* S */
#define F62_CHILLY_MA		680	/* S */
#define F62_COLD		0	/* S: not at all */
#define F62_COLD_OVER		20	/* S */
#define F62_CHARGER_WARM	490	/* S has this for 9 V only: slower */
#define F62_CHARGER_WARM_OVER	470	/* S */
#define F62_CHARGER_WARM_MA	1000
#define F62_CHARGER_HOT		650	/* not at all */
#define F62_CHARGER_HOT_OVER	600
#define F62_LOW			3000	/* mV: a battery this empty is charged slowly */
#define F62_LOW_MA		500

#define F62_FULL_MA		350	/* S: full once no more than this goes in ... */
#define F62_FULL_NEAR		100	/* S: ... and it is at most this many mV below the end */
#define F62_FULL_ABOVE		20	/* and in any case this many above it: charged by something else */
#define F62_AGAIN_LEVEL		30	/* charge again when it has lost 3 % ... */
#define F62_AGAIN_MV		200	/* ... or is this far below the end */
#define F62_NEVER_FULL_MAH	8400	/* 120 % of its 7000 mAh */

#define F62_EMPTY		3300	/* mV without a cable: the phone is to be switched off */
#define F62_EMPTY_FED		3000	/* the same with a cable that gives less than the phone uses */
#define F62_BURNING		600	/* the battery is this hot: the phone is to be switched off */
#define F62_LOOKS		3	/* what is said after one look may be a slip: this many in a row */

/* The two sensors, from the same device tree: what the ADC says at 90, 85, 80 ... -20 °C. */
#define F62_SENSOR_POINTS	23
static const short f62_battery_sensor[F62_SENSOR_POINTS] = {
	308, 360, 419, 494, 583, 683, 804, 955, 1057, 1256, 1430, 1650, 1875, 2098, 2305, 2525, 2736, 2923, 3060, 3217, 3347, 3459, 3551
};
static const short f62_charger_sensor[F62_SENSOR_POINTS] = {
	287, 338, 394, 465, 551, 648, 767, 917, 1017, 1216, 1389, 1611, 1843, 2074, 2280, 2519, 2747, 2950, 3098, 3271, 3414, 3527, 3645
};

/* Beyond the table's ends there is no temperature but a broken wire or a short circuit. */
static inline _Bool f62_temperature(const short *sensor, int adc, int *t)
{
	int i = 0;

	if (adc <= sensor[0] || adc >= sensor[F62_SENSOR_POINTS - 1])
		return 0;
	while (adc >= sensor[i + 1])
		i++;
	*t = 900 - 50 * i - 50 * (adc - sensor[i]) / (sensor[i + 1] - sensor[i]);
	return 1;
}

enum f62_why {
	F62_CHARGES,		/* it is charged; all others say why not */
	F62_NO_CABLE,
	F62_BLIND,		/* the battery or its temperature cannot be read */
	F62_NOT_5V,		/* the cable carries more than 5 V */
	F62_IS_HOT,
	F62_IS_COLD,
	F62_NEVER_FULL,		/* more went in than fits: something is wrong */
	F62_FULL,
};

struct f62_seen {	/* one look at the phone */
	unsigned int seconds;	/* since the last one */
	_Bool cable;		/* the charger chip can use what comes over the cable */
	_Bool not_5v;
	int offer_ma;		/* what the other end says it can give */
	_Bool sags;		/* it gives less: the chip has to hold back */
	_Bool gauge;		/* the next four are known */
	int mv, ma;		/* averages; ma > 0 goes into the battery */
	int level;
	_Bool holds;		/* the chip is at the end voltage, or done */
	_Bool done;
	_Bool warmth;		/* the next two are known */
	int battery, charger;
};

struct f62_rules {
	/* the settings */
	int end_mv, most_in, most_ma;

	/* what is to be done */
	enum f62_why why;
	int in_ma, ma, mv;	/* the limits: from the cable, into the battery, end voltage */
	_Bool empty, burning;	/* switch the phone off */

	/* what is remembered from look to look */
	_Bool hot, warm, cool, chilly, cold, charger_warm, charger_hot;
	_Bool full, never_full;
	int full_level;		/* the level it was full at */
	int sag_ma;		/* what the cable turned out to give */
	long long went_in;	/* mA * s since the cable was plugged in */
	unsigned int nearly_full, needs_more, nearly_empty, nearly_burning;	/* looks in a row */
};

/* Between its two limits everything stays as it is. At the start it counts as beyond. */
static inline void f62_above(_Bool *is, int now, int from, int over)
{
	*is = now >= from || (*is && now > over);
}

static inline void f62_below(_Bool *is, int now, int from, int over)
{
	*is = now <= from || (*is && now < over);
}

static inline _Bool f62_in_a_row(unsigned int *looks, _Bool is)
{
	*looks = is ? *looks + (*looks < F62_LOOKS) : 0;
	return *looks == F62_LOOKS;
}

static inline int f62_least(int a, int b)
{
	return a < b ? a : b;
}

static inline void f62_unplugged(struct f62_rules *r)
{
	r->full = r->never_full = 0;
	r->went_in = 0;
	r->sag_ma = F62_IN_MOST;
	r->nearly_full = r->needs_more = 0;
}

static inline void f62_begin(struct f62_rules *r)
{
	r->hot = r->warm = r->cool = r->chilly = r->cold = r->charger_warm = r->charger_hot = 1;
	r->nearly_empty = r->nearly_burning = 0;
	f62_unplugged(r);
}

static inline _Bool f62_warmth(struct f62_rules *r, const struct f62_seen *s)
{
	_Bool warm = r->warm;

	f62_above(&r->hot, s->battery, F62_HOT, F62_HOT_OVER);
	f62_above(&r->warm, s->battery, F62_WARM, F62_WARM_OVER);
	f62_below(&r->cool, s->battery, F62_COOL, F62_COOL_OVER);
	f62_below(&r->chilly, s->battery, F62_CHILLY, F62_CHILLY_OVER);
	f62_below(&r->cold, s->battery, F62_COLD, F62_COLD_OVER);
	f62_above(&r->charger_warm, s->charger, F62_CHARGER_WARM, F62_CHARGER_WARM_OVER);
	f62_above(&r->charger_hot, s->charger, F62_CHARGER_HOT, F62_CHARGER_HOT_OVER);
	return r->warm != warm;	/* the end voltage is another one now */
}

static inline void f62_fullness(struct f62_rules *r, const struct f62_seen *s, _Bool charging)
{
	_Bool little = s->done || (s->holds && s->ma > 0 && s->ma < F62_FULL_MA) || s->mv > r->mv + F62_FULL_ABOVE;
	_Bool less = r->warm ? s->mv < F62_WARM_AGAIN :
		     s->level <= r->full_level - F62_AGAIN_LEVEL || s->mv < r->mv - F62_AGAIN_MV;

	if (f62_in_a_row(&r->nearly_full, charging && little && s->mv >= r->mv - F62_FULL_NEAR) ||
	    (r->warm && !charging && s->mv >= F62_WARM_AGAIN)) {
		if (!r->full)
			r->full_level = s->level;
		r->full = 1;
		r->went_in = 0;
	}
	if (f62_in_a_row(&r->needs_more, r->full && less))
		r->full = 0;

	r->went_in += (long long)s->ma * s->seconds;
	if (r->went_in < 0)
		r->went_in = 0;
	if (r->went_in > F62_NEVER_FULL_MAH * 3600LL)
		r->never_full = 1;
}

/* What is to be done after this look. */
static inline void f62_decide(struct f62_rules *r, const struct f62_seen *s)
{
	_Bool charging = r->why == F62_CHARGES;

	if (!s->cable)
		f62_unplugged(r);
	if (s->warmth && f62_warmth(r, s))
		r->full = charging = 0;

	r->mv = f62_least(r->end_mv, r->warm ? F62_WARM_END : F62_END_MOST);
	if (r->mv < F62_END_LEAST)
		r->mv = F62_END_LEAST;
	r->ma = f62_least(r->most_ma, s->offer_ma > F62_IN_USB ? F62_MA_MOST : F62_MA_USB);
	if (r->cool)
		r->ma = f62_least(r->ma, F62_COOL_MA);
	if (r->charger_warm)
		r->ma = f62_least(r->ma, F62_CHARGER_WARM_MA);
	if (r->chilly)
		r->ma = f62_least(r->ma, F62_CHILLY_MA);
	if (s->mv < F62_LOW)
		r->ma = f62_least(r->ma, F62_LOW_MA);

	if (s->sags && r->in_ma > F62_IN_LEAST)	/* it stays that low until the cable is out */
		r->sag_ma = f62_least(r->sag_ma, r->in_ma - F62_IN_STEP);
	if (r->sag_ma < F62_IN_LEAST)
		r->sag_ma = F62_IN_LEAST;
	r->in_ma = f62_least(f62_least(s->offer_ma, r->sag_ma), f62_least(r->most_in, F62_IN_MOST));
	if (s->not_5v)
		r->in_ma = f62_least(r->in_ma, F62_IN_USB);

	if (s->cable && s->gauge)
		f62_fullness(r, s, charging);

	r->why = !s->cable ? F62_NO_CABLE :
		 !s->gauge || !s->warmth ? F62_BLIND :
		 s->not_5v ? F62_NOT_5V :
		 r->hot || r->charger_hot ? F62_IS_HOT :
		 r->cold ? F62_IS_COLD :
		 r->never_full ? F62_NEVER_FULL :
		 r->full ? F62_FULL : F62_CHARGES;

	r->empty = f62_in_a_row(&r->nearly_empty, s->gauge && (s->cable ? s->mv <= F62_EMPTY_FED && s->ma < 0 : s->mv <= F62_EMPTY));
	r->burning = f62_in_a_row(&r->nearly_burning, s->warmth && s->battery >= F62_BURNING);
}

#endif
