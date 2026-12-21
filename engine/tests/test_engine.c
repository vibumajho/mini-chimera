/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Scenario test executable for the engine (engine/include/chimera.h).
 *
 * Usage: test_engine <scenario>     run one scenario
 *        test_engine --list         print one "name<TAB>expected_check_count" line
 *
 * A scenario prints "CHECKS <actual>" (the number of checks it ran) and exits 0 on
 * success; any failed check reports to stderr and exits 1. Results go to stdout/stderr
 * only — the no-IO rule binds the engine library, not this test. Scenarios are
 * independent (each builds its own engine instance) so they can run in parallel. The
 * `hold` scenario additionally includes the engine's internal headers to inspect the
 * gestural score directly.
 *
 * Build (double precision, never fast-math):
 *   cc -O2 -I engine/include -I engine/src engine/src/chimera.c engine/src/ch_phoneme.c \
 *      engine/src/ch_voice.c engine/src/ch_tract.c engine/src/ch_control.c \
 *      engine/src/ch_profile.c engine/tests/test_engine.c -o test_engine -lm
 * (chimera.c includes voice_male.h/voice_bodies.h; ch_phoneme.c includes ch_phon_data.h.)
 */
#include "chimera.h"
#include "chimera_internal.h"   /* internal: the `hold` scenario inspects the score/state */

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define MAX_FRAMES 60000

static float g_buf[MAX_FRAMES];
static float g_buf2[MAX_FRAMES];
static float g_buf3[MAX_FRAMES];

static int g_checks = 0;

#define CHECK(cond)                                                                          \
    do {                                                                                     \
        g_checks++;                                                                          \
        if (!(cond)) {                                                                       \
            fprintf(stderr, "FAIL (%s:%d): %s\n", __FILE__, __LINE__, #cond);                \
            exit(1);                                                                         \
        }                                                                                    \
    } while (0)

static double buf_max_abs(const float *b, uint32_t n)
{
    double m = 0;
    uint32_t i;
    for (i = 0; i < n; i++) {
        double a = fabs((double)b[i]);
        if (a > m)
            m = a;
    }
    return m;
}

static double buf_rms(const float *b, uint32_t from, uint32_t to)
{
    double s = 0;
    uint32_t i;
    if (to > MAX_FRAMES)
        to = MAX_FRAMES;
    for (i = from; i < to; i++) {
        double x = (double)b[i];
        s += x * x;
    }
    return sqrt(s / (double)(to > from ? to - from : 1));
}

static int buf_all_finite(const float *b, uint32_t n)
{
    uint32_t i;
    for (i = 0; i < n; i++)
        if (!isfinite((double)b[i]))
            return 0;
    return 1;
}

/* a fixed phrase, rendered whole (determinism's reference; chunking's variant mirrors it
 * in small chunks). 0 on any failure. */
static int drive_whole(float *out)
{
    Chimera *c = chimera_create();
    int ok = c != NULL;
    ok = ok && chimera_set_parameter(c, CHIMERA_PARAM_PRESSURE, 9.0f) == CHIMERA_OK;
    ok = ok && chimera_set_pitch(c, 150.0f) == CHIMERA_OK;
    ok = ok && chimera_start(c, "o") == CHIMERA_OK;
    ok = ok && chimera_render(c, out, 44100) == CHIMERA_OK;
    chimera_stop(c);
    ok = ok && chimera_render(c, out + 44100, 8820) == CHIMERA_OK;
    chimera_destroy(c);
    return ok;
}

/* every ChimeraPath within bounds, every point finite */
static void head_scan(const ChimeraHead *h, int *ok, int *okc)
{
    const ChimeraPath *paths[] = {&h->skin, &h->airway, &h->tongue, &h->nasal, &h->skull, &h->brain, &h->sulcus,
                                  &h->upper_lip, &h->lower_lip, &h->velum, &h->palate, &h->jaw, &h->upper_teeth,
                                  &h->lower_teeth, &h->trachea[0], &h->trachea[1]};
    unsigned i;
    *ok = 1;
    *okc = 1;
    for (i = 0; i < sizeof paths / sizeof paths[0]; i++) {
        int q;
        if (paths[i]->count > CHIMERA_HEAD_POINTS)
            *okc = 0;
        for (q = 0; q < paths[i]->count; q++)
            if (!isfinite((double)paths[i]->points[q].x) || !isfinite((double)paths[i]->points[q].y))
                *ok = 0;
    }
    for (i = 0; i < (unsigned)h->vertebrae_count && i < 9; i++)
        if (!isfinite((double)h->vertebrae[i][0].x) || !isfinite((double)h->vertebrae[i][0].y)
            || !isfinite((double)h->vertebrae[i][1].x) || !isfinite((double)h->vertebrae[i][1].y))
            *ok = 0;
}

/* ------------------------------------------------------------------ scenarios --- */

/* 52 checks */
static void scenario_invalid(void)
{
    ChimeraHead h;
    Chimera *c = chimera_create();
    CHECK(c != NULL);
    CHECK(chimera_phoneme_valid("") == 0);
    CHECK(chimera_phoneme_valid(NULL) == 0);
    CHECK(chimera_phoneme_valid("zz") == 0);
    CHECK(chimera_phoneme_valid("QQ") == 0);
    CHECK(chimera_phoneme_valid("x!") == 0);
    CHECK(chimera_phoneme_valid("a1") == 0);
    CHECK(chimera_phoneme_valid("\xc9\x91") == 1);       /* "ɑ" */
    CHECK(chimera_phoneme_valid("a\xc9\xaa") == 1);       /* "aɪ" */
    CHECK(chimera_phoneme_valid("AA") == 1);
    CHECK(chimera_phoneme_valid("AY") == 1);
    CHECK(chimera_phoneme_valid("AY1") == 1);
    CHECK(chimera_phoneme_valid("AH0") == 1);
    CHECK(chimera_phoneme_valid("ER0") == 1);
    CHECK(chimera_phoneme_valid("t\xca\x83") == 1);      /* "tʃ" */
    CHECK(chimera_phoneme_valid("p") == 1);
    CHECK(chimera_phoneme_valid("\xca\x94") == 1);       /* "ʔ" */
    CHECK(chimera_start(c, "zz") < 0);
    CHECK(chimera_is_started(c) == 0);
    CHECK(chimera_start(c, NULL) < 0);
    CHECK(chimera_start(NULL, "AA") < 0);
    CHECK(chimera_set_pitch(c, (float)NAN) < 0);
    CHECK(chimera_set_pitch(c, 0.0f) < 0);
    CHECK(chimera_set_pitch(c, -3.0f) < 0);
    CHECK(chimera_set_pitch(c, (float)INFINITY) < 0);
    CHECK(chimera_set_pitch(c, 220.0f) == CHIMERA_OK);
    CHECK(chimera_get_pitch(c) == 220.0f);
    CHECK(chimera_set_pitch(c, 10000.0f) == CHIMERA_OK);
    CHECK(chimera_set_pitch(c, 20000.0f) < 0);
    CHECK(chimera_get_pitch(c) == 10000.0f);
    CHECK(chimera_set_pitch(c, 180.0f) == CHIMERA_OK);
    CHECK(chimera_set_body(c, (ChimeraBody)99) < 0);
    CHECK(chimera_set_body(NULL, CHIMERA_BODY_MALE) < 0);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_JAW, (float)NAN) < 0);
    CHECK(chimera_set_parameter(c, (ChimeraParameter)-1, 0.5f) < 0);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_COUNT, 0.5f) < 0);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_JAW, 99.0f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_JAW) == 2.6f);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_JAW, -99.0f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_JAW) == -0.1f);
    CHECK(chimera_get_parameter(NULL, CHIMERA_PARAM_JAW) == 0.0f);
    CHECK(chimera_render(NULL, g_buf, 100) < 0);
    CHECK(chimera_render(c, NULL, 100) < 0);
    CHECK(chimera_render(c, NULL, 0) == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 0) == CHIMERA_OK);
    CHECK(chimera_render(NULL, g_buf, 0) < 0);
    CHECK(chimera_build_head(c, NULL) < 0);
    CHECK(chimera_build_head(NULL, &h) < 0);
    chimera_stop(NULL);
    chimera_reset(NULL);
    chimera_destroy(NULL);
    CHECK(1);   /* survived the NULL calls */
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_is_started(c) == 1);
    chimera_stop(c);
    CHECK(chimera_is_started(c) == 0);
    chimera_destroy(c);
}

/* 14 checks */
static void scenario_silence(void)
{
    Chimera *c = chimera_create();
    double hold_rms, tail_rms;
    CHECK(c != NULL);
    CHECK(chimera_is_started(c) == 0);
    CHECK(chimera_render(c, g_buf, 22050) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf, 22050) < 1e-9);
    CHECK(chimera_render(c, g_buf + 22050, 11025) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf + 22050, 11025) < 1e-9);
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_is_started(c) == 1);
    CHECK(chimera_render(c, g_buf + 33075, 4410) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf + 33075, 4410) > 1e-4);
    chimera_stop(c);
    CHECK(chimera_render(c, g_buf + 37485, 17640) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf + 37485, 17640));
    hold_rms = buf_rms(g_buf, 33075, 37485);
    tail_rms = buf_rms(g_buf, 46285, 55125);
    CHECK(tail_rms < 0.2 * hold_rms + 1e-9);
    CHECK(chimera_is_started(c) == 0);
    chimera_destroy(c);
}

/* 25 checks */
static void scenario_vowel(void)
{
    Chimera *c = chimera_create();
    CHECK(c != NULL);
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_render(c, g_buf, 22050) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 22050));
    CHECK(buf_max_abs(g_buf, 22050) <= 1.05);
    CHECK(buf_rms(g_buf, 2205, 19845) > 0.01);
    CHECK(chimera_start(c, "a\xc9\xaa") == CHIMERA_OK);  /* "aɪ": restart while playing */
    CHECK(chimera_render(c, g_buf, 17640) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 17640));
    CHECK(buf_max_abs(g_buf, 17640) <= 1.05);
    CHECK(buf_rms(g_buf, 2205, 15435) > 0.005);
    CHECK(chimera_start(c, "\xc9\x9d") == CHIMERA_OK);   /* "ɝ" */
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 13230));
    CHECK(buf_max_abs(g_buf, 13230) <= 1.05);
    CHECK(buf_rms(g_buf, 2205, 11025) > 0.005);
    chimera_stop(c);
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 13230));
    CHECK(buf_max_abs(g_buf, 13230) <= 1.05);
    CHECK(chimera_start(c, "\xc9\x99") == CHIMERA_OK);   /* "ə" */
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820));
    CHECK(buf_rms(g_buf, 2205, 6615) > 0.003);
    CHECK(chimera_is_started(c) == 1);
    chimera_stop(c);
    CHECK(chimera_is_started(c) == 0);
    chimera_destroy(c);
}

/* 50 checks */
static void scenario_consonant(void)
{
    Chimera *c = chimera_create();
    CHECK(c != NULL);
    /* fricative: sustained, then released */
    CHECK(chimera_start(c, "s") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 13230));
    CHECK(buf_max_abs(g_buf, 13230) <= 1.05);
    CHECK(buf_rms(g_buf, 2205, 11025) > 0.005);
    chimera_stop(c);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820));
    /* voiceless stop: held closure, aspiration burst on stop */
    CHECK(chimera_start(c, "t") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820));
    chimera_stop(c);
    CHECK(chimera_render(c, g_buf, 3528) == CHIMERA_OK);   /* the first 80 ms after stop */
    CHECK(buf_max_abs(g_buf, 3528) > 1e-4);
    CHECK(chimera_render(c, g_buf, 10584) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 10584));
    /* affricate: hold, then fricative release */
    CHECK(chimera_start(c, "t\xca\x83") == CHIMERA_OK);    /* "tʃ" */
    CHECK(chimera_render(c, g_buf, 11025) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 11025));
    chimera_stop(c);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820));
    CHECK(buf_max_abs(g_buf, 8820) <= 1.05);
    /* trill: incrementally scheduled over a long hold */
    CHECK(chimera_start(c, "r") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 26460) == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf + 26460, 26460) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 52920));
    CHECK(buf_max_abs(g_buf, 52920) <= 1.05);
    /* measured: the sustained driven trill holds ~0.10 RMS (max ~0.27) after onset;
     * require comfortably audible, sustained sound — not merely non-silence */
    CHECK(buf_rms(g_buf, 4410, 50820) > 0.02);
    CHECK(buf_rms(g_buf, 46410, 52920) > 0.02);
    CHECK(chimera_is_started(c) == 1);
    chimera_stop(c);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820));
    /* tap: intrinsically short */
    CHECK(chimera_start(c, "\xc9\xbe") == CHIMERA_OK);     /* "ɾ" */
    CHECK(chimera_is_started(c) == 1);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 0);
    CHECK(buf_all_finite(g_buf, 8820));
    /* nasal: sustained hum */
    CHECK(chimera_start(c, "m") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
    CHECK(buf_rms(g_buf, 2205, 11025) > 0.003);
    CHECK(buf_all_finite(g_buf, 13230));
    chimera_stop(c);
    /* glottal fricative: breathy */
    CHECK(chimera_start(c, "h") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820));
    CHECK(buf_rms(g_buf, 2205, 6615) > 0.002);
    chimera_stop(c);
    /* glottal stop: finite and bounded through hold and release */
    CHECK(chimera_start(c, "\xca\x94") == CHIMERA_OK);     /* "ʔ" */
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820));
    CHECK(buf_max_abs(g_buf, 8820) <= 1.05);
    chimera_stop(c);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410));
    chimera_destroy(c);
}

/* 168 checks */
static void scenario_bodies(void)
{
    const ChimeraBody all[3] = {CHIMERA_BODY_MALE, CHIMERA_BODY_FEMALE, CHIMERA_BODY_CHILD};
    Chimera *c = chimera_create();
    int b, p;
    CHECK(c != NULL);
    for (b = 0; b < 3; b++) {
        CHECK(chimera_set_body(c, all[b]) == CHIMERA_OK);
        CHECK(chimera_get_body(c) == all[b]);
        CHECK(chimera_start(c, "i") == CHIMERA_OK);
        CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
        CHECK(buf_all_finite(g_buf, 13230));
        CHECK(buf_max_abs(g_buf, 13230) <= 1.05);
        CHECK(buf_rms(g_buf, 2205, 11025) > 0.003);
        chimera_stop(c);
    }
    /* a real blend */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 0.5f) == CHIMERA_OK);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_AGE, 0.5f) == CHIMERA_OK);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_BLENDED);
    CHECK(chimera_start(c, "u") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 13230));
    CHECK(buf_max_abs(g_buf, 13230) <= 1.05);
    CHECK(buf_rms(g_buf, 2205, 11025) > 0.003);
    chimera_stop(c);
    /* an explicit pitch survives body and mix changes */
    CHECK(chimera_set_pitch(c, 180.0f) == CHIMERA_OK);
    CHECK(chimera_set_body(c, CHIMERA_BODY_FEMALE) == CHIMERA_OK);
    CHECK(chimera_get_pitch(c) == 180.0f);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 0.25f) == CHIMERA_OK);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_AGE, 0.75f) == CHIMERA_OK);
    CHECK(chimera_get_pitch(c) == 180.0f);
    /* parameter metadata: names, units, ranges, defaults (29 parameters) */
    for (p = 0; p < CHIMERA_PARAM_COUNT; p++) {
        float mn = 0.0f, mx = 0.0f, d;
        CHECK(chimera_parameter_name((ChimeraParameter)p) != NULL);
        CHECK(chimera_parameter_unit((ChimeraParameter)p) != NULL);
        chimera_parameter_range((ChimeraParameter)p, &mn, &mx);
        CHECK(mn < mx);
        d = chimera_parameter_default((ChimeraParameter)p);
        CHECK(d >= mn && d <= mx);
    }
    /* out-of-range finite values clamp; gender/age stay 0..1 */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 2.0f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GENDER) == 1.0f);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_BLENDED);   /* age is still 0.75: child-heavy mix */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_AGE, -1.0f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_AGE) == 0.0f);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_FEMALE);    /* gender 1, age 0: the whole female */
    /* defaults: male adult, the source's defaults */
    CHECK(chimera_parameter_default(CHIMERA_PARAM_GENDER) == 0.0f);
    CHECK(chimera_parameter_default(CHIMERA_PARAM_AGE) == 0.0f);
    CHECK(chimera_parameter_default(CHIMERA_PARAM_PRESSURE) == 8.0f);
    CHECK(chimera_parameter_default(CHIMERA_PARAM_GLIDE) == 0.06f);
    /* source round-trip */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GLIDE, 0.2f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GLIDE) == 0.2f);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_BREATHINESS, 0.4f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_BREATHINESS) == 0.4f);
    /* articulator round-trip */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_JAW, 1.5f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_JAW) == 1.5f);
    chimera_destroy(c);
}

/* 46 checks — the atomic body-mix setter: identical audio to sequential gender/age,
 * both clamps, non-finite/NULL rejection with state untouched, default-vs-explicit
 * pitch, source preservation, active-phoneme stop into exact rest */
static void scenario_body_mix(void)
{
    Chimera *c = chimera_create();
    CHECK(c != NULL);
    /* atomic result matches sequential gender/age, sample for sample */
    CHECK(chimera_set_body_mix(c, 0.25f, 0.75f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GENDER) == 0.25f);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_AGE) == 0.75f);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_BLENDED);
    CHECK(chimera_start(c, "u") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
    chimera_destroy(c);
    c = chimera_create();
    CHECK(c != NULL);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 0.25f) == CHIMERA_OK);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_AGE, 0.75f) == CHIMERA_OK);
    CHECK(chimera_start(c, "u") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf2, 13230) == CHIMERA_OK);
    CHECK(memcmp(g_buf, g_buf2, 13230 * (int)sizeof(float)) == 0);
    /* both values clamp */
    CHECK(chimera_set_body_mix(c, 2.0f, -1.0f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GENDER) == 1.0f);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_AGE) == 0.0f);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_FEMALE);
    CHECK(chimera_set_body_mix(c, -3.0f, 9.0f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GENDER) == 0.0f);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_AGE) == 1.0f);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_CHILD);
    /* non-finite and NULL rejected, state untouched */
    CHECK(chimera_set_body_mix(c, (float)NAN, 0.5f) < 0);
    CHECK(chimera_set_body_mix(c, 0.5f, (float)INFINITY) < 0);
    CHECK(chimera_set_body_mix(NULL, 0.5f, 0.5f) < 0);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GENDER) == 0.0f);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_AGE) == 1.0f);
    /* pitch: the default follows the mix until set, then survives every mix change */
    chimera_destroy(c);
    c = chimera_create();
    CHECK(c != NULL);
    CHECK(chimera_get_pitch(c) == 112.0f);   /* the male body's default */
    CHECK(chimera_set_body_mix(c, 1.0f, 0.0f) == CHIMERA_OK);
    CHECK(chimera_get_pitch(c) == 205.0f);   /* the female body's default */
    CHECK(chimera_set_pitch(c, 180.0f) == CHIMERA_OK);
    CHECK(chimera_set_body_mix(c, 0.1f, 0.9f) == CHIMERA_OK);
    CHECK(chimera_get_pitch(c) == 180.0f);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_BLENDED);   /* male .09 / female .01 / child .90 */
    /* source parameters preserved across the rebuild */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GLIDE, 0.2f) == CHIMERA_OK);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_BREATHINESS, 0.4f) == CHIMERA_OK);
    CHECK(chimera_set_body_mix(c, 0.6f, 0.2f) == CHIMERA_OK);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GLIDE) == 0.2f);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_BREATHINESS) == 0.4f);
    /* an active phoneme stops, and rest is exact */
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf, 4410) > 1e-4);
    CHECK(chimera_set_body_mix(c, 0.4f, 0.6f) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 0);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf, 8820) < 1e-9);
    chimera_destroy(c);
}

/* 27 checks — crosses the hold-extension threshold without rendering 30 s. The tick is
 * driven directly at a `now` inside the threshold window relative to the ORIGINAL hold
 * end, so the gesture endpoints stay coherent (hold_end is never moved behind the
 * gestures' backs). Internal headers (ch_control_t's gestural score, the phoneme
 * state's hold_end/trill_next). */
static void scenario_hold(void)
{
    Chimera *c = chimera_create();
    ch_control_t *ctl;
    ch_phoneme_state_t *ph;
    ch_gesture_t snap[CH_SCORE_CAP];
    int i, n, nb, n_short, n_ext, rcok, n_burst, n_breath, n_sustain, found_breath;
    double now_drive, orig_hold, expected_new, delta, snap_breath_t1;
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    /* --- a held diphthong: the sustaining gestures plus its finite first component --- */
    CHECK(chimera_start(c, "a\xc9\xaa") == CHIMERA_OK);   /* "aɪ" */
    CHECK(chimera_render(c, g_buf, 128) == CHIMERA_OK);   /* exactly two control steps */
    orig_hold = (double)ph->hold_end;
    CHECK(orig_hold == (double)CH_PHON_HOLD);   /* coherent: laid out from clock ~0 */
    n = ctl->score.n;
    CHECK(n > 0);
    n_short = 0;
    for (i = 0; i < n; i++)
        if ((uint32_t)ctl->score.g[i].tag == ph->tag && (double)ctl->score.g[i].t1 < orig_hold - 0.05)
            n_short++;
    CHECK(n_short >= 1);   /* the diphthong's first component is finite */
    /* cross the threshold: now inside (hold_end - CH_REARM_MARGIN, hold_end); the
     * gesture endpoints stay coherent, so the tick's real semantics are exercised */
    for (i = 0; i < n; i++)
        snap[i] = ctl->score.g[i];
    now_drive = orig_hold - (double)CH_REARM_MARGIN / 2.0;
    expected_new = now_drive + (double)CH_PHON_HOLD;
    delta = expected_new - orig_hold;
    ch_phoneme_tick(ph, ctl, (ch_real)now_drive);
    CHECK((double)ph->hold_end == expected_new);
    CHECK(ctl->score.n == n);                 /* extension adds nothing */
    CHECK(ctl->score.dropped == 0);           /* and drops nothing */
    n_ext = 0;
    rcok = 1;
    for (i = 0; i < ctl->score.n; i++) {
        const ch_gesture_t *g = &ctl->score.g[i], *s0 = &snap[i];
        if ((uint32_t)g->tag != ph->tag)
            continue;
        if ((double)s0->t1 >= orig_hold - 0.05) {   /* it sustained the hold */
            n_ext++;
            if (fabs((double)g->t1 - ((double)s0->t1 + delta)) > 1e-9)
                rcok = 0;   /* slid in place, its own offset kept */
            if (fabs((double)s0->t1 - orig_hold) <= 0.05 && fabs((double)g->t1 - expected_new) > 1e-9)
                rcok = 0;   /* offset-0 gestures land exactly on the new hold end */
        } else if ((double)g->t1 != (double)s0->t1) {
            rcok = 0;       /* the short first component untouched */
        }
    }
    CHECK(n_ext >= 1);
    CHECK(rcok);
    CHECK(chimera_render(c, g_buf, 64) == CHIMERA_OK);   /* still plays after the extension */
    CHECK((double)ph->hold_end == expected_new);         /* the render's own tick is a no-op */
    CHECK(buf_all_finite(g_buf, 192));
    chimera_destroy(c);

    /* --- a held trill: the finite bursts stay, only the breath sustains --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "r") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 128) == CHIMERA_OK);
    n_burst = 0;
    orig_hold = (double)ph->hold_end;
    for (i = 0; i < ctl->score.n; i++)
        if ((uint32_t)ctl->score.g[i].tag == ph->tag && (double)ctl->score.g[i].t1 < orig_hold - 0.05)
            n_burst++;
    CHECK(n_burst >= 1);
    nb = ctl->score.n;
    for (i = 0; i < nb; i++)
        snap[i] = ctl->score.g[i];
    /* the snapshot's breath gesture (non-NaN breath target): its exact t1, for the
     * in-place comparison after the crossing step */
    found_breath = 0;
    snap_breath_t1 = -1.0;
    for (i = 0; i < ctl->score.n; i++)
        if ((uint32_t)snap[i].tag == ph->tag && snap[i].targets[CH_BREATH] == snap[i].targets[CH_BREATH]) {
            found_breath = 1;
            snap_breath_t1 = (double)snap[i].t1;
        }
    CHECK(found_breath);
    CHECK(fabs(snap_breath_t1 - orig_hold) <= 0.05);   /* the breath sustains the hold */
    now_drive = orig_hold - (double)CH_REARM_MARGIN / 2.0;
    ph->trill_next = (ch_real)(now_drive + 0.01);      /* schedule from `now`: no 25 s backlog */
    expected_new = now_drive + (double)CH_PHON_HOLD;
    ch_phoneme_tick(ph, ctl, (ch_real)now_drive);
    CHECK((double)ph->hold_end == expected_new);
    CHECK(ctl->score.dropped == 0);
    /* the breath gesture — the only same-tag gesture carrying a breath target — slid to
     * the new hold end (its offset was 0); the old bursts are untouched, the newly
     * scheduled ones stay finite, and the breath is the only sustaining gesture */
    n_breath = 0;
    n_sustain = 0;
    rcok = 1;
    for (i = 0; i < ctl->score.n; i++) {
        const ch_gesture_t *g = &ctl->score.g[i];
        if ((uint32_t)g->tag != ph->tag)
            continue;
        if ((double)g->t1 >= expected_new - 0.05)
            n_sustain++;
        if (g->targets[CH_BREATH] == g->targets[CH_BREATH]) {
            n_breath++;
            if ((double)g->t1 != expected_new)
                rcok = 0;
        } else if ((double)g->t1 >= expected_new - 0.05) {
            rcok = 0;   /* a burst was extended */
        } else if (i < nb && (double)snap[i].t1 < orig_hold - 0.05 && (double)g->t1 != (double)snap[i].t1) {
            rcok = 0;   /* a pre-existing burst was touched (the tick only appends) */
        }
    }
    CHECK(n_breath == 1);
    CHECK(n_sustain == 1);
    CHECK(rcok);
    CHECK(chimera_render(c, g_buf, 64) == CHIMERA_OK);   /* still plays after the extension */
    CHECK(buf_all_finite(g_buf, 192));
    chimera_destroy(c);
}

/* 124 checks — the ARPAbet catalog: exact count, every symbol non-NULL/nonempty/valid,
 * unique uppercase ASCII, stable first/last order, out-of-range NULL. No instance. */
static void scenario_catalog(void)
{
    uint32_t n = chimera_arpabet_count(), i, j;
    int bad = 0;
    CHECK(n == 39);   /* the resolver's ARPAbet table, as documented */
    for (i = 0; i < n; i++) {
        const char *sym = chimera_arpabet_symbol(i);
        CHECK(sym != NULL);
        CHECK(sym[0] != '\0');
        CHECK(chimera_phoneme_valid(sym) == 1);   /* every listed symbol is accepted */
    }
    for (i = 0; i < n; i++) {
        const char *sym = chimera_arpabet_symbol(i);
        for (j = 0; j < i; j++)
            if (strcmp(sym, chimera_arpabet_symbol(j)) == 0)
                bad = 1;   /* a duplicate entry */
        for (j = 0; sym[j]; j++)
            if (sym[j] < 'A' || sym[j] > 'Z')
                bad = 1;   /* base ARPAbet symbols are uppercase ASCII (no IPA leaked) */
    }
    CHECK(bad == 0);
    /* stable order, pinned at both ends (the resolver table's sequence) */
    CHECK(strcmp(chimera_arpabet_symbol(0), "AA") == 0);
    CHECK(strcmp(chimera_arpabet_symbol(n - 1), "ZH") == 0);
    /* out of range: NULL, never a crash or a wrapped index */
    CHECK(chimera_arpabet_symbol(n) == NULL);
    CHECK(chimera_arpabet_symbol(n + 7) == NULL);
    CHECK(chimera_arpabet_symbol(UINT32_MAX) == NULL);
}

/* one symbol's expected metadata (3 checks; marks the category as seen when asked) */
static void expect_info(const char *sym, ChimeraPhonemeCategory cat, int sus, int *seen)
{
    ChimeraPhonemeInfo info;
    CHECK(chimera_phoneme_info(sym, &info) == CHIMERA_OK);
    CHECK(info.category == cat);
    CHECK(info.sustained == sus);
    if (seen)
        seen[cat] = 1;
}

#define ARPA_META_N ((int)(sizeof ARPA_META / sizeof ARPA_META[0]))

/* 243 checks — the phoneme metadata API: every ARPAbet catalog entry against an
 * independent expected table, representative direct IPA input, every category
 * reachable in the full inventory, the sustained/momentary distinctions (stops,
 * affricates, taps and the glottal stop are NOT sustained), stressed ARPAbet
 * inheriting its base symbol's metadata, stable pinned category names, and the
 * invalid-input guards. No instance, no rendering: runs in milliseconds. */
static void scenario_phoneme_info(void)
{
    /* the expected metadata of every base ARPAbet symbol, kept independent of the
     * engine's tables (the test must know what to expect without reading them) */
    static const struct {
        const char *sym;
        ChimeraPhonemeCategory cat;
        int sus;
    } ARPA_META[] = {
        {"AA", CHIMERA_PHONEME_VOWEL, 1},       {"AE", CHIMERA_PHONEME_VOWEL, 1},
        {"AH", CHIMERA_PHONEME_VOWEL, 1},       {"AO", CHIMERA_PHONEME_VOWEL, 1},
        {"AW", CHIMERA_PHONEME_VOWEL, 1},       {"AY", CHIMERA_PHONEME_VOWEL, 1},
        {"EH", CHIMERA_PHONEME_VOWEL, 1},       {"ER", CHIMERA_PHONEME_VOWEL, 1},
        {"EY", CHIMERA_PHONEME_VOWEL, 1},       {"IH", CHIMERA_PHONEME_VOWEL, 1},
        {"IY", CHIMERA_PHONEME_VOWEL, 1},       {"OW", CHIMERA_PHONEME_VOWEL, 1},
        {"OY", CHIMERA_PHONEME_VOWEL, 1},       {"UH", CHIMERA_PHONEME_VOWEL, 1},
        {"UW", CHIMERA_PHONEME_VOWEL, 1},       {"B", CHIMERA_PHONEME_STOP, 0},
        {"CH", CHIMERA_PHONEME_AFFRICATE, 0},   {"D", CHIMERA_PHONEME_STOP, 0},
        {"DH", CHIMERA_PHONEME_FRICATIVE, 1},   {"F", CHIMERA_PHONEME_FRICATIVE, 1},
        {"G", CHIMERA_PHONEME_STOP, 0},         {"HH", CHIMERA_PHONEME_GLOTTAL, 1},
        {"JH", CHIMERA_PHONEME_AFFRICATE, 0},   {"K", CHIMERA_PHONEME_STOP, 0},
        {"L", CHIMERA_PHONEME_LATERAL, 1},      {"M", CHIMERA_PHONEME_NASAL, 1},
        {"N", CHIMERA_PHONEME_NASAL, 1},        {"NG", CHIMERA_PHONEME_NASAL, 1},
        {"P", CHIMERA_PHONEME_STOP, 0},         {"R", CHIMERA_PHONEME_APPROXIMANT, 1},
        {"S", CHIMERA_PHONEME_FRICATIVE, 1},    {"SH", CHIMERA_PHONEME_FRICATIVE, 1},
        {"T", CHIMERA_PHONEME_STOP, 0},         {"TH", CHIMERA_PHONEME_FRICATIVE, 1},
        {"V", CHIMERA_PHONEME_FRICATIVE, 1},    {"W", CHIMERA_PHONEME_APPROXIMANT, 1},
        {"Y", CHIMERA_PHONEME_APPROXIMANT, 1},  {"Z", CHIMERA_PHONEME_FRICATIVE, 1},
        {"ZH", CHIMERA_PHONEME_FRICATIVE, 1},
    };
    /* sized by the enum: an appended category breaks the build instead of drifting */
    static const char *const CAT_NAMES[CHIMERA_PHONEME_GLOTTAL + 1] = {
        "vowel", "nasal", "fricative", "approximant", "lateral", "stop", "affricate", "tap", "trill",
        "glottal"};
    uint32_t n = chimera_arpabet_count(), i;
    int hit[ARPA_META_N] = {0};
    int seen[CHIMERA_PHONEME_GLOTTAL + 1] = {0};
    int k, all;
    ChimeraPhonemeInfo info;
    CHECK(n == 39);   /* the catalog this scenario's table describes (as catalog pins) */
    /* every catalog entry is described, and its metadata matches the expectation */
    for (i = 0; i < n; i++) {
        const char *sym = chimera_arpabet_symbol(i);
        int j;
        for (j = 0; j < ARPA_META_N && strcmp(ARPA_META[j].sym, sym) != 0; j++)
            ;
        CHECK(j < ARPA_META_N);
        expect_info(sym, ARPA_META[j].cat, ARPA_META[j].sus, seen);
        hit[j] = 1;
    }
    all = 1;
    for (k = 0; k < ARPA_META_N; k++)
        if (!hit[k])
            all = 0;
    CHECK(all);   /* no stale row: the expected table is exactly the catalog */
    /* representative direct IPA input, one or more of every table row kind */
    expect_info("\xc9\x91", CHIMERA_PHONEME_VOWEL, 1, seen);        /* "ɑ" */
    expect_info("a\xc9\xaa", CHIMERA_PHONEME_VOWEL, 1, seen);       /* "aɪ": diphthongs are vowels */
    expect_info("\xc9\x9d", CHIMERA_PHONEME_VOWEL, 1, seen);        /* "ɝ": r-coloured vowel */
    expect_info("\xc9\x99", CHIMERA_PHONEME_VOWEL, 1, seen);        /* "ə" */
    expect_info("\xc5\x8b", CHIMERA_PHONEME_NASAL, 1, seen);        /* "ŋ" */
    expect_info("\xc3\xa7", CHIMERA_PHONEME_FRICATIVE, 1, seen);    /* "ç" */
    expect_info("\xc9\xa5", CHIMERA_PHONEME_APPROXIMANT, 1, seen);  /* "ɥ" */
    expect_info("\xca\x8e", CHIMERA_PHONEME_LATERAL, 1, seen);      /* "ʎ" */
    expect_info("\xc9\xa2", CHIMERA_PHONEME_STOP, 0, seen);         /* "ɢ": hold/release, not sustained */
    expect_info("d\xca\x91", CHIMERA_PHONEME_AFFRICATE, 0, seen);   /* "dʑ": closure + fricative release */
    expect_info("\xc9\xbe", CHIMERA_PHONEME_TAP, 0, seen);          /* "ɾ": momentary */
    expect_info("\xca\x80", CHIMERA_PHONEME_TRILL, 1, seen);        /* "ʀ": held, bursts scheduled */
    expect_info("h", CHIMERA_PHONEME_GLOTTAL, 1, seen);             /* open glottis: holds */
    expect_info("\xc9\xa6", CHIMERA_PHONEME_GLOTTAL, 1, seen);      /* "ɦ": breathy, holds */
    expect_info("\xca\x94", CHIMERA_PHONEME_GLOTTAL, 0, seen);      /* "ʔ": the glottal stop does not */
    /* a stress digit inherits its base symbol's metadata ("AH0" is schwa) */
    expect_info("AH0", CHIMERA_PHONEME_VOWEL, 1, NULL);
    expect_info("ER0", CHIMERA_PHONEME_VOWEL, 1, NULL);
    expect_info("AY1", CHIMERA_PHONEME_VOWEL, 1, NULL);
    /* every category is reachable across catalog + IPA */
    for (k = 0; k <= CHIMERA_PHONEME_GLOTTAL; k++)
        CHECK(seen[k] == 1);
    /* stable names, pinned exactly */
    for (k = 0; k <= CHIMERA_PHONEME_GLOTTAL; k++) {
        const char *nm = chimera_phoneme_category_name((ChimeraPhonemeCategory)k);
        CHECK(nm != NULL && strcmp(nm, CAT_NAMES[k]) == 0);
    }
    CHECK(chimera_phoneme_category_name((ChimeraPhonemeCategory)-1) == NULL);
    CHECK(chimera_phoneme_category_name(CHIMERA_PHONEME_GLOTTAL + 1) == NULL);
    CHECK(chimera_phoneme_category_name((ChimeraPhonemeCategory)99) == NULL);
    /* invalid inputs: error, never a category */
    CHECK(chimera_phoneme_info(NULL, &info) == CHIMERA_ERR_INVALID);
    CHECK(chimera_phoneme_info("", &info) == CHIMERA_ERR_INVALID);
    CHECK(chimera_phoneme_info("zz", &info) == CHIMERA_ERR_INVALID);
    CHECK(chimera_phoneme_info("QQ", &info) == CHIMERA_ERR_INVALID);
    CHECK(chimera_phoneme_info("x!", &info) == CHIMERA_ERR_INVALID);
    CHECK(chimera_phoneme_info("a1", &info) == CHIMERA_ERR_INVALID);
    CHECK(chimera_phoneme_info("aaaaaaaaaaaaaaaa", &info) == CHIMERA_ERR_INVALID);   /* 16 chars: too long */
    CHECK(chimera_phoneme_info("\xc9\x91", NULL) == CHIMERA_ERR_INVALID);
}

/* 28 checks */
static void scenario_determinism(void)
{
    Chimera *c1, *c2;
    int i, rcok;
    uint32_t done;
    CHECK(drive_whole(g_buf));    /* run A */
    CHECK(drive_whole(g_buf2));   /* run B: a fresh instance, the same calls */
    CHECK(memcmp(g_buf, g_buf2, 52920 * (int)sizeof(float)) == 0);
    /* a different body and a consonant, twice */
    for (i = 0; i < 2; i++) {
        Chimera *c = chimera_create();
        CHECK(c != NULL);
        CHECK(chimera_set_body(c, CHIMERA_BODY_CHILD) == CHIMERA_OK);
        CHECK(chimera_set_parameter(c, CHIMERA_PARAM_ROUGHNESS, 0.4f) == CHIMERA_OK);
        CHECK(chimera_start(c, "s") == CHIMERA_OK);
        CHECK(chimera_render(c, i == 0 ? g_buf : g_buf2, 13230) == CHIMERA_OK);
        chimera_stop(c);
        CHECK(chimera_render(c, i == 0 ? g_buf : g_buf2, 4410) == CHIMERA_OK);
        chimera_destroy(c);
    }
    CHECK(memcmp(g_buf, g_buf2, 17640 * (int)sizeof(float)) == 0);
    /* two instances alive at once, interleaved, each matches the reference */
    c1 = chimera_create();
    c2 = chimera_create();
    CHECK(c1 != NULL && c2 != NULL);
    CHECK(chimera_set_parameter(c1, CHIMERA_PARAM_PRESSURE, 9.0f) == CHIMERA_OK);
    CHECK(chimera_set_parameter(c2, CHIMERA_PARAM_PRESSURE, 9.0f) == CHIMERA_OK);
    CHECK(chimera_set_pitch(c1, 150.0f) == CHIMERA_OK);
    CHECK(chimera_set_pitch(c2, 150.0f) == CHIMERA_OK);
    CHECK(chimera_start(c1, "o") == CHIMERA_OK);
    CHECK(chimera_start(c2, "o") == CHIMERA_OK);
    rcok = 1;
    done = 0;
    while (done < 44100) {
        uint32_t n = 44100 - done < 1000 ? 44100 - done : 1000;
        if (chimera_render(c1, g_buf + done, n) != CHIMERA_OK)
            rcok = 0;
        if (chimera_render(c2, g_buf2 + done, n) != CHIMERA_OK)
            rcok = 0;
        done += n;
    }
    CHECK(rcok);
    CHECK(memcmp(g_buf, g_buf2, 44100 * (int)sizeof(float)) == 0);
    /* reset recovers: back to silence, no phoneme */
    chimera_reset(c1);
    CHECK(chimera_is_started(c1) == 0);
    CHECK(chimera_render(c1, g_buf3, 13230) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf3, 13230) < 1e-9);
    chimera_destroy(c1);
    chimera_destroy(c2);
}

/* 8 checks */
static void scenario_chunking(void)
{
    static const uint32_t SIZES[] = {1, 17, 64, 512, 4096, 300, 33, 1};
    Chimera *c;
    uint32_t done, k = 0;
    int rcok;
    CHECK(drive_whole(g_buf));   /* the reference, rendered in two whole calls */
    c = chimera_create();
    CHECK(c != NULL);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_PRESSURE, 9.0f) == CHIMERA_OK);
    CHECK(chimera_set_pitch(c, 150.0f) == CHIMERA_OK);
    CHECK(chimera_start(c, "o") == CHIMERA_OK);
    rcok = 1;
    done = 0;
    while (done < 44100) {
        uint32_t n = SIZES[k++ % (sizeof SIZES / sizeof SIZES[0])];
        if (n > 44100 - done)
            n = 44100 - done;
        if (chimera_render(c, g_buf2 + done, n) != CHIMERA_OK)
            rcok = 0;
        done += n;
    }
    CHECK(rcok);
    chimera_stop(c);
    done = 44100;
    while (done < 52920) {
        uint32_t n = 7;
        if (n > 52920 - done)
            n = 52920 - done;
        if (chimera_render(c, g_buf2 + done, n) != CHIMERA_OK)
            rcok = 0;
        done += n;
    }
    CHECK(rcok);
    CHECK(memcmp(g_buf, g_buf2, 52920 * (int)sizeof(float)) == 0);
    chimera_destroy(c);
}

/* 35 checks */
static void scenario_head(void)
{
    ChimeraHead h;
    Chimera *c = chimera_create();
    int ok, okc;
    CHECK(c != NULL);
    CHECK(chimera_build_head(c, &h) == CHIMERA_OK);
    CHECK(h.skin.count > 0);
    CHECK(h.airway.count > 0);
    CHECK(h.tongue.count > 0);
    CHECK(h.nasal.count > 0);
    CHECK(h.skull.count > 0);
    CHECK(h.brain.count > 0);
    CHECK(h.upper_lip.count == 12);
    CHECK(h.lower_lip.count == 12);
    CHECK(h.velum.count == 11);
    CHECK(h.palate.count == 10);
    CHECK(h.jaw.count > 0);
    CHECK(h.upper_teeth.count == 5);
    CHECK(h.lower_teeth.count == 7);
    CHECK(h.trachea[0].count == 2);
    CHECK(h.trachea[1].count == 2);
    CHECK(h.vertebrae_count >= 1 && h.vertebrae_count <= 9);
    head_scan(&h, &ok, &okc);
    CHECK(ok);
    CHECK(okc);
    CHECK(h.eye_rx > 0.0f && isfinite((double)h.eye_rx));
    CHECK(h.eye_ry > 0.0f && isfinite((double)h.eye_ry));
    /* the head follows the articulation and the body */
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_JAW, 1.8f) == CHIMERA_OK);
    CHECK(chimera_build_head(c, &h) == CHIMERA_OK);
    head_scan(&h, &ok, &okc);
    CHECK(ok);
    CHECK(okc);
    CHECK(chimera_set_body(c, CHIMERA_BODY_FEMALE) == CHIMERA_OK);
    CHECK(chimera_build_head(c, &h) == CHIMERA_OK);
    head_scan(&h, &ok, &okc);
    CHECK(ok);
    CHECK(okc);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 0.5f) == CHIMERA_OK);
    CHECK(chimera_build_head(c, &h) == CHIMERA_OK);
    head_scan(&h, &ok, &okc);
    CHECK(ok);
    chimera_destroy(c);
}

/* ------------------------------------------------------------------ the list --- */

static const struct {
    const char *name;
    int expected;
    void (*fn)(void);
} SCENARIOS[] = {
    {"invalid", 52, scenario_invalid},
    {"silence", 14, scenario_silence},
    {"vowel", 25, scenario_vowel},
    {"consonant", 50, scenario_consonant},
    {"bodies", 168, scenario_bodies},
    {"body_mix", 46, scenario_body_mix},
    {"hold", 27, scenario_hold},
    {"catalog", 124, scenario_catalog},
    {"phoneme_info", 243, scenario_phoneme_info},
    {"determinism", 28, scenario_determinism},
    {"chunking", 8, scenario_chunking},
    {"head", 35, scenario_head},
};

int main(int argc, char **argv)
{
    unsigned i;
    if (argc >= 2 && strcmp(argv[1], "--list") == 0) {
        for (i = 0; i < sizeof SCENARIOS / sizeof SCENARIOS[0]; i++)
            printf("%s\t%d\n", SCENARIOS[i].name, SCENARIOS[i].expected);
        return 0;
    }
    if (argc != 2) {
        fprintf(stderr, "usage: %s <scenario>|--list\n", argv[0]);
        return 2;
    }
    for (i = 0; i < sizeof SCENARIOS / sizeof SCENARIOS[0]; i++)
        if (strcmp(SCENARIOS[i].name, argv[1]) == 0) {
            SCENARIOS[i].fn();
            printf("CHECKS %d\n", g_checks);
            return 0;
        }
    fprintf(stderr, "unknown scenario: %s\n", argv[1]);
    return 2;
}
