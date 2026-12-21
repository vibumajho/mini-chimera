/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 Jameson Hodge (CHIMERA, https://github.com/jamesondh/chimera-vocal-synth)
 * C port for the M-VAVE FM-1: Copyright (c) 2026 Shan-Sherif.
 *
 * PORT MODIFICATION (mini-chimera-nrpn-poc): this port imports only the literal
 * full-physics path (ch_voice.c; the FM-1's fast path ch_fast.c is not imported), so what
 * remains here is that path's shared base: the math, CHIMERA's PRNG, the glottis and the
 * control-step bookkeeping, all as CHIMERA has them. The firmware branches are removed —
 * the MPL-2.0 fastmath.h include, the FM-1's approximate maths, the .c1_text RAM
 * sections and the CH_FAR long-call plumbing, and the freestanding declarations:
 * desktop builds use <math.h> and nothing else, never fast-math. Everything here is
 * static. */
#ifndef CH_COMMON_H
#define CH_COMMON_H
#include "ch_voice.h"
#include <math.h>    /* PORT MODIFICATION: always libm (was CH_FM1/CH_FREESTANDING/<math.h>) */

/* PORT MODIFICATION: the FM-1's RAM-section/CH_FAR placement machinery is removed, with
 * CH_HOT; desktop builds are plain code. The always-inline hint on the shared helpers
 * stays (harmless, and the literal path's inner loops read better inlined). */
#define CH_INLINE static inline __attribute__((always_inline))

#ifdef CH_FLOAT
#define R(x) ((ch_real)(x##f))
#define EXP expf
#define POW powf
#define SIN sinf
#define COS cosf
#define TANH tanhf
#define ATAN2 atan2f
#define ACOS acosf
#define HYPOT hypotf
/* |x| by clearing the sign bit (fabsf is a call in a -fno-builtin build) */
static inline float ch_fabsf(float x)
{
    union { float f; uint32_t u; } b;
    b.f = x;
    b.u &= 0x7fffffffu;
    return b.f;
}
#define FABS ch_fabsf
/* PORT MODIFICATION (mini-chimera-nrpn-poc): the CH_FASTMATH substitutes (a hand-rolled
 * sqrt/cos) are removed; this engine is never built with fast-math and uses libm. */
#define SQRT sqrtf
#else
#define R(x) ((ch_real)(x))
#define SQRT sqrt
#define EXP exp
#define POW pow
#define SIN sin
#define COS cos
#define TANH tanh
#define FABS fabs
#define ATAN2 atan2
#define ACOS acos
#define HYPOT hypot
#endif
#ifndef EXP2
#define EXP2(x) POW(R(2.0), (x))   /* CHIMERA's pow(2, x): the double build stays exact */
#endif

/* physics.rs, CGS */
#define RHO R(1.14e-3)
#define C_SOUND R(35000.0)
#define MU R(1.86e-4)
#define NU (MU / RHO)
#define RHO_C2 (RHO * C_SOUND * C_SOUND)
#define RE_CRIT R(1800.0)
#define CH_PI R(3.14159265358979323846)
#define CH_TAU R(6.28318530717958647692)
#define TINY R(1e-30)

CH_INLINE ch_real mn(ch_real a, ch_real b) { return a < b ? a : b; }
CH_INLINE ch_real mx(ch_real a, ch_real b) { return a > b ? a : b; }
CH_INLINE ch_real clampr(ch_real x, ch_real lo, ch_real hi) { return x < lo ? lo : x > hi ? hi : x; }
/* JavaScript's Math.round (halves up), as CHIMERA's js_round */
CH_INLINE long js_round_c(ch_real x)
{
    ch_real y = x + R(0.5);
    long i = (long)y;
    if ((ch_real)i > y)
        i--;
    return i;
}
CH_INLINE void tiny(ch_real *x) { if (FABS(*x) < TINY) *x = 0; }
CH_INLINE ch_real smoothstep(ch_real e0, ch_real e1, ch_real x)
{
    ch_real t = clampr((x - e0) / (e1 - e0), 0, 1);
    return t * t * (R(3.0) - R(2.0) * t);
}

/* ------------------------------------------------------------ math.rs Rng (mulberry32) --- */
CH_INLINE ch_real rng_next(uint32_t *s)
{
    uint32_t t;
    *s += 0x6d2b79f5u;
    t = *s;
    t = (t ^ (t >> 15)) * (t | 1u);
    t ^= t + (t ^ (t >> 7)) * (t | 61u);
#ifdef CH_FLOAT
    /* the top 24 bits, which a float holds exactly (no double arithmetic on the FM-1) */
    return (ch_real)(int32_t)((t ^ (t >> 14)) >> 8) * R(5.9604645e-8);
#else
    return (ch_real)((double)(t ^ (t >> 14)) / 4294967296.0);
#endif
}
CH_INLINE ch_real rng_bipolar(uint32_t *s) { return rng_next(s) * R(2.0) - R(1.0); }
CH_INLINE ch_real rng_gauss(uint32_t *s)
{
    ch_real a = rng_next(s), b = rng_next(s), c = rng_next(s), d = rng_next(s);
    return (a + b + c + d - R(2.0)) * R(1.7320508);
}

/* ------------------------------------------------------------------- sources/glottis.rs --- */
static const ch_glottis_params_t DEFAULT_GLOTTIS = {
    110.0, 0.16, 0.0, 0.006, 0.62, 0.62, 0.6, 0.7, 0.004, 0.03, 0.0, 6.0, 6.0, 0.0, 0.0, 0.0, 0.0,
};

static void glottis_init(ch_glottis_t *g, ch_real fs)
{
    int i;
    ch_real f[3];
    g->p = DEFAULT_GLOTTIS;
    g->fs = fs;
    g->phase = 0;
    g->cycle_amp = 1;
    g->cycle_period_scale = 1;
    g->cycle_index = 0;
    g->chaos_x = R(0.37);
    g->vib_phase = 0;
    g->rng = 777;
    /* Drift::new(fs / 32, 0.3, 4242) */
    g->drift_rng = 4242;
    f[0] = R(0.3);
    f[1] = R(0.3) * R(3.0);
    f[2] = R(0.3) * R(9.0);
    for (i = 0; i < 3; i++) {
        g->drift_y[i] = 0;
        g->drift_a[i] = EXP((-CH_TAU * f[i]) / (fs / R(32.0)));
    }
    g->drift_value = 0;
    g->drift_counter = 0;
    g->pitch_factor = 1;
    g->voicing = 0;
    g->voicing_sm = 0;
    g->dp_sm = 0;
    g->dp_coef = R(1.0) - EXP(-CH_TAU * R(30.0) / fs);
    g->voice_coef = R(1.0) - EXP(-CH_TAU * R(25.0) / fs);
    g->area = 0;
    g->f0_now = 110;
    g->threshold = R(2.5) * R(980.665);
    g->static_sm = 0;
    g->closure_sm = 0;
    g->amp_sm = 0;
    g->sm_coef = R(1.0) - EXP(R(-1.0) / (R(0.004) * fs));
}

static ch_real drift_step(ch_glottis_t *g)
{
    ch_real s = 0;
    int i;
    for (i = 0; i < 3; i++) {
        ch_real a = g->drift_a[i];
        g->drift_y[i] = a * g->drift_y[i] + SQRT(R(1.0) - a * a) * rng_gauss(&g->drift_rng);
        s += g->drift_y[i] / ((ch_real)i + R(1.0));
    }
    return s / R(1.4);
}

static ch_real shape(ch_real ph, ch_real oq, ch_real skew, ch_real sharp)
{
    ch_real t, s, u, soft, hard;
    if (ph >= oq)
        return 0;
    t = ph / oq;
    s = clampr(skew, R(0.3), R(0.9));
    if (t < s)
        return R(0.5) - R(0.5) * COS((CH_PI * t) / s);
    u = (t - s) / (R(1.0) - s);
    soft = R(0.5) + R(0.5) * COS(CH_PI * u);
    hard = COS(R(0.5) * CH_PI * u);
    return soft + (hard - soft) * sharp;
}

static inline ch_real glottis_next(ch_glottis_t *g, ch_real dp)
{
    const ch_glottis_params_t p = g->p;
    ch_real f0, pressure_gate, adduct_gate, target, oq, pulse, effort_scale, sc, vib, statics, a;
    g->dp_sm += g->dp_coef * (dp - g->dp_sm);

    g->drift_counter -= 1;
    if (g->drift_counter <= 0) {
        ch_real cents;
        g->drift_counter = 32;
        g->drift_value = drift_step(g);
        g->vib_phase += ((p.vibrato_rate * R(32.0)) / g->fs) * (R(1.0) + R(0.04) * g->drift_value);
        if (g->vib_phase > R(1.0))
            g->vib_phase -= R(1.0);
        cents = p.vibrato_depth * SIN(CH_TAU * g->vib_phase) + p.drift * g->drift_value;
        g->pitch_factor = EXP2(cents / R(1200.0));
    }
    f0 = p.f0 * g->pitch_factor;
    if (p.fry > 0)
        f0 = f0 * (R(1.0) - p.fry) + mn(f0, R(48.0)) * p.fry;
    g->f0_now = f0;

    pressure_gate = smoothstep(g->threshold * R(0.8), g->threshold * R(1.6), g->dp_sm);
    adduct_gate = R(1.0) - smoothstep(R(0.08), R(0.22), g->static_sm - p.chink);
    target = pressure_gate * adduct_gate * (R(1.0) - g->closure_sm);
    g->voicing_sm += g->voice_coef * (target - g->voicing_sm);
    g->voicing = g->voicing_sm;

    g->phase += (f0 / g->fs) / g->cycle_period_scale;
    if (g->phase >= R(1.0)) {
        ch_real alt, chaos_p = 0, chaos_a = 0;
        g->phase -= R(1.0);
        g->cycle_index += 1;
        alt = (g->cycle_index & 1) ? R(1.0) : R(-1.0);
        if (p.chaos > 0) {
            ch_real r = R(2.9) + R(1.1) * mn(R(1.0), p.chaos), dev;
            g->chaos_x = r * g->chaos_x * (R(1.0) - g->chaos_x);
            if (!(g->chaos_x > 0 && g->chaos_x < R(1.0)))
                g->chaos_x = R(0.37);
            dev = g->chaos_x - R(0.5);
            chaos_p = R(0.45) * p.chaos * dev;
            chaos_a = R(1.1) * p.chaos * dev;
        }
        g->cycle_period_scale = R(1.0) + p.jitter * rng_gauss(&g->rng) + p.diplophonia * R(0.08) * alt + chaos_p;
        g->cycle_period_scale = clampr(g->cycle_period_scale, R(0.55), R(1.8));
        g->cycle_amp = mx(R(0.12), R(1.0) + p.shimmer * rng_gauss(&g->rng) - p.diplophonia * R(0.35) * (alt > 0 ? R(1.0) : R(0.0)) + chaos_a);
    }

    oq = clampr(p.open_quotient - R(0.18) * (p.effort - R(0.5)), R(0.25), R(0.98));
    if (p.fry > 0)
        oq = oq * (R(1.0) - p.fry) + R(0.28) * p.fry;
    pulse = shape(g->phase, oq, p.skew, p.closure_sharpness);
    if (p.fry > R(0.3)) {
        ch_real ph2 = g->phase - R(0.38);
        if (ph2 > 0)
            pulse += R(0.55) * smoothstep(R(0.3), R(0.8), p.fry) * shape(ph2, oq * R(0.8), p.skew, p.closure_sharpness);
    }
    effort_scale = R(0.45) + R(0.75) * p.effort;
    sc = g->sm_coef;
    g->amp_sm += sc * (p.amplitude * effort_scale - g->amp_sm);
    g->closure_sm += sc * (p.closure - g->closure_sm);
    g->static_sm += sc * (p.abduction + p.chink - g->static_sm);
    vib = g->amp_sm * g->cycle_amp * g->voicing_sm * pulse;
    statics = g->static_sm * (R(1.0) - R(0.92) * g->closure_sm);
    a = mx(0, vib + statics);
    g->area = a;
    return a;
}

static void glottis_flush_tiny(ch_glottis_t *g)
{
    tiny(&g->dp_sm);
    tiny(&g->voicing_sm);
    tiny(&g->amp_sm);
    tiny(&g->closure_sm);
    tiny(&g->static_sm);
}

/* -------------------------------------------------------------- airway/network.rs: control --- */
static inline void init_state(ch_voice_t *v)
{
    int k, j;
    v->t = R(1.0) / v->fs;
    v->inv_t = v->fs;
    for (k = 0; k < v->n; k++) {
        v->p[k] = 0;
        v->area_target[k] = v->area[k];
        v->amin_target[k] = v->amin[k];
        v->dx_target[k] = v->dx[k];
        v->area_step[k] = v->amin_step[k] = v->dx_step[k] = 0;
        v->inv_amin[k] = v->inv_lsum[k] = v->half_l[k] = v->half_r[k] = v->sqrt_a[k] = 0;
        v->flow_sum[k] = v->spill[k] = v->vol_src1[k] = v->vol_src2[k] = 0;
        v->wall_y[k] = v->wall_v[k] = 0;
    }
    for (j = 0; j < v->nb; j++) {
        v->u[j] = v->mom[j] = v->l_prev[j] = v->psrc[j] = v->branch_area[j] = 0;
        v->port_area_target[j] = v->port_area[j];
        v->port_area_step[j] = 0;
    }
    for (j = 0; j < v->nr; j++)
        v->rad_ul[j] = v->rad_l_prev[j] = v->rad_u[j] = 0;
    v->rad_prev_total = 0;
    v->n_noise = 0;
    v->rng = 12345;
    v->p_lung = v->p_lung_now = v->p_lung_step = 0;
    v->dc_x = v->dc_y = v->lim_env = 0;
    v->lim_hold = 0;
    glottis_init(&v->glottis, v->fs);
}

/* AirwayNetwork::set_noise_sources: filter states of a source whose (src, fwd) persists are kept */
static void set_noise_sources(ch_voice_t *v, const ch_noise_t *list, int n)
{
    ch_noise_t next[CH_MAXNOISE];
    int i, j;
    if (n > CH_MAXNOISE)
        n = CH_MAXNOISE;
    for (i = 0; i < n; i++) {
        const ch_noise_t *prev = 0;
        for (j = 0; j < v->n_noise; j++)
            if (v->noise[j].src == list[i].src && v->noise[j].fwd == list[i].fwd) {
                prev = &v->noise[j];
                break;
            }
        next[i] = list[i];
        next[i].hp = prev ? prev->hp : 0;
        next[i].lp1 = prev ? prev->lp1 : 0;
        next[i].lp2 = prev ? prev->lp2 : 0;
        next[i].level = 0;
    }
    for (i = 0; i < n; i++)
        v->noise[i] = next[i];
    v->n_noise = (uint8_t)n;
}

static void flush_state(ch_voice_t *v)
{
    int k, j;
    for (k = 0; k < v->n; k++) {
        if (!v->fixed[k])
            v->p[k] = 0;
        v->wall_v[k] = 0;
        if (FABS(v->wall_y[k]) < R(1e-12))
            v->wall_y[k] = 0;
    }
    for (j = 0; j < v->nb; j++)
        v->u[j] = v->mom[j] = 0;
    for (j = 0; j < v->nr; j++)
        v->rad_ul[j] = 0;
}

static void flush_tiny(ch_voice_t *v)
{
    int k, j;
    for (k = 0; k < v->n; k++) {
        if (!v->fixed[k])
            tiny(&v->p[k]);
        tiny(&v->wall_v[k]);
        tiny(&v->wall_y[k]);
        tiny(&v->vol_src1[k]);
        tiny(&v->vol_src2[k]);
    }
    for (j = 0; j < v->nb; j++) {
        tiny(&v->u[j]);
        tiny(&v->mom[j]);
    }
    for (j = 0; j < v->nr; j++) {
        tiny(&v->rad_ul[j]);
        tiny(&v->rad_u[j]);
    }
    tiny(&v->rad_prev_total);
    for (j = 0; j < v->n_noise; j++) {
        tiny(&v->noise[j].hp);
        tiny(&v->noise[j].lp1);
        tiny(&v->noise[j].lp2);
        tiny(&v->noise[j].level);
    }
}

static void begin_block(ch_voice_t *v, int samples)
{
    ch_real inv = R(1.0) / mx(R(1.0), (ch_real)samples), max_p = 0;
    int k, j;
    for (k = 0; k < v->n; k++) {
        v->area_step[k] = (v->area_target[k] - v->area[k]) * inv;
        v->amin_step[k] = (v->amin_target[k] - v->amin[k]) * inv;
        v->dx_step[k] = (v->dx_target[k] - v->dx[k]) * inv;
        if (!v->fixed[k]) {
            ch_real ap = FABS(v->p[k]);
            if (ap > max_p)
                max_p = ap;
        }
    }
    if (max_p < R(1e-9)) {
        ch_real max_u = 0;
        for (j = 0; j < v->nb; j++)
            max_u = mx(max_u, FABS(v->u[j]));
        if (max_u < R(1e-9))
            flush_state(v);
    }
    for (j = 0; j < v->nb; j++)
        if (v->b_kind[j] == CH_PORT)
            v->port_area_step[j] = (v->port_area_target[j] - v->port_area[j]) * inv;
    flush_tiny(v);
}

/* the network part of HumanVoice::control() (airway.apply's targets, begin_block), then its tail */
static inline void block_common(ch_voice_t *v, const ch_block_t *b)
{
    int k, j;
    for (k = 0; k < v->n; k++) {
        v->area_target[k] = b->area_target[k];
        v->amin_target[k] = b->amin_target[k];
        v->dx_target[k] = b->dx_target[k];
    }
    for (j = 0; j < v->nb; j++)
        v->port_area_target[j] = b->port_area_target[j];
    set_noise_sources(v, b->noise, b->n_noise);
    begin_block(v, v->ctrl_every);
    glottis_flush_tiny(&v->glottis);
    tiny(&v->dc_x);
    tiny(&v->dc_y);
    tiny(&v->lim_env);
    v->glottis.p = b->glottis;
    v->p_lung = b->p_lung;
    if (v->p_lung == 0)
        tiny(&v->p_lung_now);
    v->p_lung_step = (v->p_lung - v->p_lung_now) / (ch_real)v->ctrl_every;
}

/* -------------------------------------------------------------- airway/network.rs: step --- */
static inline void compute_noise(ch_voice_t *v)
{
    ch_real scale = v->noise_scale * SQRT(R(96000.0) / v->fs);
    ch_real sat = R(12000.0) * R(12000.0) - RE_CRIT * RE_CRIT;
    int i;
    for (i = 0; i < v->n_noise; i++) {
        ch_noise_t *s = &v->noise[i];
        ch_real a = v->branch_area[s->src], u = v->u[s->src], amp = 0, w, hp_out, val;
        if (a > v->closed_area) {
            /* Re = v·d_h/ν with d_h = 2√(A/π) → Re = |U|·2/(ν·√(πA)) */
            ch_real re = (FABS(u) * R(2.0)) / (NU * SQRT(CH_PI * a));
            if (re > RE_CRIT) {
                ch_real x = re * re - RE_CRIT * RE_CRIT;
                amp = (s->gain * scale * x) / (R(1.0) + x / sat);
            }
        }
        /* white → high-pass (1st order) → 2nd-order low-pass */
        w = rng_bipolar(&v->rng) * R(1.732);
        s->hp += (R(1.0) - s->hp_coef) * (w - s->hp);
        hp_out = w - s->hp;
        s->lp1 += s->lp_coef * (hp_out - s->lp1);
        s->lp2 += s->lp_coef * (s->lp1 - s->lp2);
        s->level = amp;
        if (amp == 0)
            continue;
        val = amp * s->lp2;
        if (u >= 0)
            v->psrc[s->fwd] += val;
        else
            v->psrc[s->bwd] -= val;
    }
}

#endif
