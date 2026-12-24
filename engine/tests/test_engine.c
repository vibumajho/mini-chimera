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

/* ch_phoneme.c's expansion-set accessors (see their comment there): declared here,
 * not in ch_phoneme.h, because the catalog scenario below derives the canonical
 * catalog's expected entry set from the actual calibrated tables plus this set —
 * so a supported form cannot be silently omitted from the catalog. */
uint32_t ch_phoneme_expand_count(void);
const char *ch_phoneme_expand_ipa(uint32_t index);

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
 * pitch, source preservation, and a sounding phoneme continuing through the mix (the
 * seamless body morph) */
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
    /* a sounding phoneme continues through the change: the seamless body morph (still
     * started, finite, audible) */
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf, 4410) > 1e-4);
    CHECK(chimera_set_body_mix(c, 0.4f, 0.6f) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 8820) && buf_rms(g_buf, 220, 8820) > 0.003);
    chimera_destroy(c);
}

/* ------------------------------------------------------- the body morph --- */

/* the audio state, score layout and phoneme scalars a body morph must preserve (the
 * phoneme's table pointers and the gesture targets are what a real change legitimately
 * re-points, so they are compared separately) */
typedef struct {
    ch_glottis_t glottis;
    ch_real t, p[CH_MAXN], wall_y[CH_MAXN], wall_v[CH_MAXN], u[CH_MAXB], mom[CH_MAXB];
    uint32_t voice_rng;
    ch_real clock, gate, f0, p_lung;
    int score_n;
    uint32_t dropped;
    ch_gesture_t score[CH_SCORE_CAP];
    ch_phoneme_state_t phon;
    double pitch;
} morph_snap_t;

static void morph_snap(const Chimera *c, morph_snap_t *s)
{
    int i;
    memset(s, 0, sizeof *s);
    s->glottis = c->voice.glottis;
    s->t = c->voice.t;
    s->voice_rng = c->voice.rng;
    for (i = 0; i < CH_MAXN; i++) {
        s->p[i] = c->voice.p[i];
        s->wall_y[i] = c->voice.wall_y[i];
        s->wall_v[i] = c->voice.wall_v[i];
    }
    for (i = 0; i < CH_MAXB; i++) {
        s->u[i] = c->voice.u[i];
        s->mom[i] = c->voice.mom[i];
    }
    s->clock = c->ctrl.clock;
    s->gate = c->ctrl.gate;
    s->f0 = c->ctrl.f0;
    s->p_lung = c->ctrl.p_lung;
    s->score_n = c->ctrl.score.n;
    s->dropped = c->ctrl.score.dropped;
    for (i = 0; i < c->ctrl.score.n; i++)
        s->score[i] = c->ctrl.score.g[i];
    s->phon = c->phon;
    s->pitch = c->pitch;
}

/* the network's pressures, branch flows, wall state and glottis, plus the control's
 * clock/gate/pitch-glide/lung pressure: everything a morph rides through untouched */
static int audio_state_equal(const morph_snap_t *a, const morph_snap_t *b)
{
    return a->t == b->t && a->voice_rng == b->voice_rng
        && memcmp(a->p, b->p, sizeof a->p) == 0
        && memcmp(a->wall_y, b->wall_y, sizeof a->wall_y) == 0
        && memcmp(a->wall_v, b->wall_v, sizeof a->wall_v) == 0
        && memcmp(a->u, b->u, sizeof a->u) == 0
        && memcmp(a->mom, b->mom, sizeof a->mom) == 0
        && memcmp(&a->glottis, &b->glottis, sizeof a->glottis) == 0
        && a->clock == b->clock && a->gate == b->gate && a->f0 == b->f0 && a->p_lung == b->p_lung;
}

/* == with NaN == NaN (the gestures' unset speed/release_hold are NaN) */
static int req(ch_real a, ch_real b)
{
    return a == b || (a != a && b != b);
}

/* the score's layout: count, drops and every gesture's t0/t1/ramps/strength/speed/
 * release_hold/tag (targets excluded: a real change re-targets them) */
static int score_timing_equal(const morph_snap_t *a, const morph_snap_t *b)
{
    int i;
    if (a->score_n != b->score_n || a->dropped != b->dropped)
        return 0;
    for (i = 0; i < a->score_n; i++) {
        const ch_gesture_t *x = &a->score[i], *y = &b->score[i];
        if (!req(x->t0, y->t0) || !req(x->t1, y->t1) || !req(x->ramp_in, y->ramp_in) || !req(x->ramp_out, y->ramp_out)
            || !req(x->strength, y->strength) || !req(x->speed, y->speed) || !req(x->release_hold, y->release_hold)
            || !req(x->tag, y->tag))
            return 0;
    }
    return 1;
}

/* the phoneme's live state except its table rows (they re-point on a real change) */
static int phon_state_equal(const morph_snap_t *a, const morph_snap_t *b)
{
    const ch_phoneme_state_t *x = &a->phon, *y = &b->phon;
    return x->active == y->active && x->next_tag == y->next_tag && x->tag == y->tag
        && x->hold_end == y->hold_end && x->tap_end == y->tap_end && x->sustainable == y->sustainable
        && x->is_vowel == y->is_vowel && x->dip == y->dip && x->trill == y->trill
        && x->manner == y->manner && x->voiced == y->voiced && x->nasal == y->nasal
        && x->glottal == y->glottal && x->trill_next == y->trill_next
        && x->previous_was_s == y->previous_was_s;
}

/* 121 checks — the seamless body morph: body/mix changes while a phoneme sounds do not
 * stop it and do not reset the audio state (pressures, flows, wall, glottis phase,
 * gate, clock, hold_end, tags, score timing); the phoneme's rows and its same-tag
 * gestures re-target to the new body's tables (diphthong parts included) with the
 * special targets keeping their meaning (alveolar constants, nasal velum, source
 * controls, trill neutral opens); a same-value write is a full no-op; sequential
 * gender+age matches one atomic mix with no phoneme; a release tail keeps playing; a
 * reset still stops and resets on the morphed body. */
static void scenario_body_morph(void)
{
    morph_snap_t snap, after;
    ch_phoneme_ref_t ref;
    Chimera *c, *c2;
    ch_control_t *ctl;
    ch_phoneme_state_t *ph;
    int i, k, ok;

    /* --- a held vowel through individual and atomic changes --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_rms(g_buf, 220, 4410) > 0.005);
    morph_snap(c, &snap);
    /* individual: gender */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 1.0f) == CHIMERA_OK);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_FEMALE);
    CHECK(chimera_is_started(c) == 1);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    CHECK(ch_phoneme_resolve(&c->tab, "\xc9\x91", &ref) == 1 && ref.valid && ph->vow == ref.vow);
    {
        int vow_ok = 0, breath_kept = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            if ((uint32_t)g->tag != ph->tag)
                continue;
            if (g->targets[CH_BREATH] == g->targets[CH_BREATH])
                breath_kept = g->targets[CH_BREATH] == 1.0;
            else {
                vow_ok = 1;
                for (k = 0; k < CH_NARTIC; k++)
                    if (!req(g->targets[k], ref.vow->t[k]))
                        vow_ok = 0;
            }
        }
        CHECK(vow_ok && breath_kept);
    }
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410));
    CHECK(buf_rms(g_buf, 220, 4410) > 0.005);
    /* individual: age */
    morph_snap(c, &snap);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_AGE, 1.0f) == CHIMERA_OK);
    CHECK(chimera_get_body(c) == CHIMERA_BODY_CHILD);
    CHECK(chimera_is_started(c) == 1);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.005);
    /* atomic: a blend while sounding */
    morph_snap(c, &snap);
    CHECK(chimera_set_body_mix(c, 0.25f, 0.75f) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.003);
    chimera_destroy(c);

    /* --- a held diphthong: both parts retarget to the new body's rows --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "a\xc9\xaa") == CHIMERA_OK);   /* "aɪ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(ph->dip == 1);
    morph_snap(c, &snap);
    CHECK(chimera_set_body(c, CHIMERA_BODY_CHILD) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tab == &c->tab && ph->def == 0 && ph->is_vowel == 1);
    CHECK(ch_phoneme_resolve(&c->tab, "a\xc9\xaa", &ref) == 1 && ref.valid);
    CHECK(ph->vow == ref.vow && ph->vow2 == ref.vow2);
    {
        int first_ok = 0, second_ok = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            int artic = 1;
            if ((uint32_t)g->tag != ph->tag)
                continue;
            for (k = CH_NARTIC; k < CH_NCONTROL; k++)
                if (g->targets[k] == g->targets[k])
                    artic = 0;   /* the breath gesture */
            if (!artic)
                continue;
            if ((double)g->t1 < (double)ph->hold_end - 0.05) {
                first_ok = 1;   /* the finite first component */
                for (k = 0; k < CH_NARTIC; k++)
                    if (!req(g->targets[k], ref.vow->t[k]))
                        first_ok = 0;
            } else {
                second_ok = 1;   /* the sustaining second component */
                for (k = 0; k < CH_NARTIC; k++)
                    if (!req(g->targets[k], ref.vow2->t[k]))
                        second_ok = 0;
            }
        }
        CHECK(first_ok && second_ok);
    }
    morph_snap(c, &after);
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    CHECK(audio_state_equal(&snap, &after));
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.003);
    chimera_destroy(c);

    /* --- a nasal: the velum posture and the source controls keep their meaning --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "m") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    morph_snap(c, &snap);
    CHECK(chimera_set_body_mix(c, 0.5f, 0.5f) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    morph_snap(c, &after);
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    {
        int velum_kept = 0, breath_kept = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            if ((uint32_t)g->tag != ph->tag)
                continue;
            if (g->targets[CH_VELUM] == g->targets[CH_VELUM])
                velum_kept = g->targets[CH_VELUM] == 0.45;
            if (g->targets[CH_BREATH] == g->targets[CH_BREATH])
                breath_kept = g->targets[CH_BREATH] == 1.0;
        }
        CHECK(velum_kept && breath_kept);
    }
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.002);
    chimera_destroy(c);

    /* --- a trill: the neutral open halves keep; the bursts follow the new row --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "r") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);   /* a few bursts in */
    morph_snap(c, &snap);
    CHECK(chimera_set_body(c, CHIMERA_BODY_FEMALE) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK((double)ph->trill_next == (double)snap.phon.trill_next);
    CHECK(ch_phoneme_resolve(&c->tab, "r", &ref) == 1 && ref.valid && ph->def == ref.def);
    {
        int n_open = 0, n_burst = 0, burst_bad = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            int dom_match = 1, neutral = 1, has_artic = 0;
            if ((uint32_t)g->tag != ph->tag)
                continue;
            for (k = 0; k < CH_NARTIC; k++) {
                if (g->targets[k] != g->targets[k]) {
                    if (ref.def->dominant & (1u << k))
                        dom_match = 0;
                } else {
                    has_artic = 1;
                    if (!(ref.def->dominant & (1u << k)))
                        dom_match = 0;
                    if (g->targets[k] != CH_NEUTRAL[k])
                        neutral = 0;
                }
            }
            if (!has_artic)
                continue;   /* the breath */
            if (dom_match && neutral) {
                n_open++;   /* the neutral open half, kept */
                continue;
            }
            n_burst++;
            for (k = 0; k < CH_NARTIC; k++)
                if (g->targets[k] == g->targets[k] && !req(g->targets[k], ref.def->t[k]))
                    burst_bad = 1;   /* a burst key off the new row */
        }
        CHECK(n_open >= 1 && n_burst >= 1 && burst_bad == 0);
    }
    morph_snap(c, &after);
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    CHECK(chimera_render(c, g_buf, 13230) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 13230) && buf_rms(g_buf, 220, 13230) > 0.01);
    chimera_destroy(c);

    /* --- a release tail: stopped, then a body change mid-tail keeps it playing --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "t") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    chimera_stop(c);
    CHECK(chimera_is_started(c) == 0);
    CHECK(chimera_render(c, g_buf, 64) == CHIMERA_OK);   /* into the aspiration */
    morph_snap(c, &snap);
    CHECK(chimera_set_body_mix(c, 0.2f, 0.8f) == CHIMERA_OK);
    CHECK(ch_phoneme_resolve(&c->tab, "t", &ref) == 1 && ref.valid);
    CHECK(ph->def == ref.def && ph->tab == &c->tab);   /* the tail's rows re-pointed */
    CHECK(ph->active == 0);
    morph_snap(c, &after);
    CHECK(score_timing_equal(&snap, &after));   /* the tail's gestures keep their timing */
    CHECK(phon_state_equal(&snap, &after));
    CHECK(chimera_render(c, g_buf, 4000) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4064));
    CHECK(buf_max_abs(g_buf + 64, 3936) > 1e-4);   /* the aspiration played on */
    chimera_destroy(c);

    /* --- a same-value write is a full no-op --- */
    c = chimera_create();
    c2 = chimera_create();
    CHECK(c != NULL);
    CHECK(c2 != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);
    CHECK(chimera_start(c2, "\xc9\x91") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(chimera_render(c2, g_buf2, 4410) == CHIMERA_OK);
    morph_snap(c, &snap);
    CHECK(chimera_set_body_mix(c, 0.0f, 0.0f) == CHIMERA_OK);    /* already the values */
    CHECK(chimera_set_body(c, CHIMERA_BODY_MALE) == CHIMERA_OK); /* already the body */
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 0.0f) == CHIMERA_OK);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    CHECK(snap.pitch == after.pitch);
    CHECK(ph->def == snap.phon.def && ph->vow == snap.phon.vow && ph->tab == snap.phon.tab);
    {
        int same = 1;
        for (i = 0; i < ctl->score.n; i++)
            if (memcmp(ctl->score.g[i].targets, snap.score[i].targets, sizeof snap.score[i].targets) != 0)
                same = 0;
        CHECK(same);
    }
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(chimera_render(c2, g_buf2, 4410) == CHIMERA_OK);
    CHECK(memcmp(g_buf, g_buf2, 4410 * (int)sizeof(float)) == 0);   /* audio unperturbed */
    chimera_destroy(c);
    chimera_destroy(c2);

    /* --- sequential gender+age == one atomic mix, no phoneme --- */
    c = chimera_create();
    c2 = chimera_create();
    CHECK(c != NULL);
    CHECK(c2 != NULL);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_GENDER, 0.3f) == CHIMERA_OK);
    CHECK(chimera_set_parameter(c, CHIMERA_PARAM_AGE, 0.7f) == CHIMERA_OK);
    CHECK(chimera_set_body_mix(c2, 0.3f, 0.7f) == CHIMERA_OK);
    CHECK(chimera_get_pitch(c) == chimera_get_pitch(c2));   /* the same default pitch */
    CHECK(chimera_get_body(c) == CHIMERA_BODY_BLENDED && chimera_get_body(c2) == CHIMERA_BODY_BLENDED);
    CHECK(chimera_start(c, "u") == CHIMERA_OK);
    CHECK(chimera_start(c2, "u") == CHIMERA_OK);
    ok = chimera_render(c, g_buf, 13230) == CHIMERA_OK && chimera_render(c2, g_buf2, 13230) == CHIMERA_OK;
    CHECK(ok);
    CHECK(memcmp(g_buf, g_buf2, 13230 * (int)sizeof(float)) == 0);
    chimera_destroy(c);
    chimera_destroy(c2);

    /* --- reset still stops and resets, on the morphed body --- */
    c = chimera_create();
    CHECK(c != NULL);
    CHECK(chimera_set_body_mix(c, 0.2f, 0.8f) == CHIMERA_OK);
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_max_abs(g_buf, 2205) > 1e-4);
    morph_snap(c, &snap);
    chimera_reset(c);
    CHECK(chimera_is_started(c) == 0);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_GENDER) == 0.2f);
    CHECK(chimera_get_parameter(c, CHIMERA_PARAM_AGE) == 0.8f);
    CHECK(chimera_get_pitch(c) == (float)snap.pitch);   /* body and its pitch kept */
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

/* 115 checks — the mid-note phoneme transition (chimera_transition): a sounding
 * phoneme hands over to a new one with co-articulation, not a retrigger — still
 * started, the tag incremented, the old gestures ramped out exactly at the transition
 * clock (no gate change; these handovers carry no stop/affricate release because the
 * outgoing phoneme is a vowel or a fricative here, and a finished tap hands over
 * without one — the sequencing scenario covers the stop/affricate releases at live
 * boundaries), the new rows/gestures/hold_end installed fresh, the audio state
 * (pressures, flows, wall, glottis phase, clock/gate/pitch/lung pressure) and the
 * articulators' x/v untouched, finite audible output straight through, and an
 * incoming second selection not reinitializing the voice either; a held stop's
 * closure hands over without aspirating and its stop later plays the NEW phoneme's
 * aspiration; fricative->vowel, diphthong and tap handovers (the tap ends
 * intrinsically, hands over anyway); with nothing open it is exactly chimera_start
 * (byte-identical audio, fresh and after a stop); an invalid symbol leaves every
 * scrap of state untouched; a body change after a transition retargets the
 * transition-installed gestures in place. Internal headers inspect the
 * score/state. */
static void scenario_phoneme_transition(void)
{
    morph_snap_t snap, snap2, after;
    ch_phoneme_ref_t ref;
    Chimera *c, *c2;
    ch_control_t *ctl;
    ch_phoneme_state_t *ph;
    ch_real x_snap[CH_NARTIC], v_snap[CH_NARTIC];
    uint32_t old_tag;
    double old_clock;
    int i, k, n, av_ok, ok;

    /* --- a sustained vowel A->B mid-note: one note, two phonemes --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK(buf_rms(g_buf, 220, 4410) > 0.005);
    old_tag = ph->tag;
    old_clock = (double)ctl->clock;
    morph_snap(c, &snap);
    for (k = 0; k < CH_NARTIC; k++) {
        x_snap[k] = ctl->x[k];
        v_snap[k] = ctl->v[k];
    }
    CHECK(chimera_transition(c, "i") == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);   /* the note never stopped */
    CHECK(ph->tag == old_tag + 1 && ph->next_tag == ph->tag);
    CHECK((double)ph->hold_end == old_clock + (double)CH_PHON_HOLD);   /* a fresh hold */
    CHECK(ph->is_vowel == 1 && ph->dip == 0 && ph->def == 0);
    CHECK(ch_phoneme_resolve(&c->tab, "i", &ref) == 1 && ref.valid && ph->vow == ref.vow
          && ph->vow2 == 0);   /* the new row installed */
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));   /* pitch/gate/pressure/glottis phase/history */
    av_ok = 1;
    for (k = 0; k < CH_NARTIC; k++)
        if (ctl->x[k] != x_snap[k] || ctl->v[k] != v_snap[k])
            av_ok = 0;
    CHECK(av_ok);   /* the articulators' motion was not touched either */
    {
        int old_kept = 0, old_over = 0, stray = 0, n_new = 0, sustain = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            if ((uint32_t)g->tag == old_tag) {
                old_kept++;
                if ((double)g->t1 > (double)ctl->clock + 1e-9)
                    old_over = 1;   /* every old gesture ramps out at the handover */
            } else if ((uint32_t)g->tag == ph->tag) {
                n_new++;
                if ((double)g->t1 >= (double)ph->hold_end - 0.05)
                    sustain++;   /* the new gestures sustain to the new hold end */
            } else
                stray = 1;   /* nothing but the two tags appeared */
        }
        CHECK(old_kept == 2 && old_over == 0);
        CHECK(n_new >= 2 && sustain >= 2 && stray == 0);
    }
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410));
    CHECK(buf_rms(g_buf, 220, 4410) > 0.005);   /* audible straight through the handover */
    /* the incoming second selection also does not reinitialize the voice */
    morph_snap(c, &snap2);
    CHECK(chimera_transition(c, "u") == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 2);
    CHECK(ch_phoneme_resolve(&c->tab, "u", &ref) == 1 && ref.valid && ph->vow == ref.vow);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap2, &after));
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205) && buf_rms(g_buf, 110, 2205) > 0.003);
    chimera_destroy(c);

    /* --- a held stop's closure hands over without aspirating; its stop later plays
     *     the NEW phoneme's aspiration --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "u") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(chimera_transition(c, "t") == CHIMERA_OK);   /* into a held stop closure */
    CHECK(chimera_is_started(c) == 1);
    CHECK(ch_phoneme_resolve(&c->tab, "t", &ref) == 1 && ref.valid && ph->def == ref.def
          && ph->manner == CH_M_STOP && ph->sustainable == 1);
    {
        int aspiration = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            if ((uint32_t)g->tag == ph->tag && g->targets[CH_ABDUCTION] == g->targets[CH_ABDUCTION]
                && g->targets[CH_ABDUCTION] == 0.36)
                aspiration = 1;   /* the held stop must not aspirate into the handover */
        }
        CHECK(aspiration == 0);
    }
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    {
        double stop_clock = (double)ctl->clock;
        chimera_stop(c);
        CHECK(chimera_is_started(c) == 0);
        n = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            if ((uint32_t)g->tag == ph->tag && g->targets[CH_ABDUCTION] == g->targets[CH_ABDUCTION]
                && g->targets[CH_ABDUCTION] == 0.36 && (double)g->t0 == stop_clock
                && fabs((double)g->t1 - stop_clock - 0.02) < 1e-9)
                n++;   /* the new phoneme's aspiration, laid at the stop clock */
        }
        CHECK(n == 1);
    }
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205));
    CHECK(buf_max_abs(g_buf, 2205) > 1e-4);   /* the aspiration actually plays */
    chimera_destroy(c);

    /* --- consonant -> vowel inside the note --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "s") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;
    morph_snap(c, &snap);
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 1 && ph->is_vowel == 1);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205) && buf_rms(g_buf, 110, 2205) > 0.003);
    chimera_destroy(c);

    /* --- into a diphthong: both calibrated parts install under the new tag --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "\xc9\x9b") == CHIMERA_OK);   /* "ɛ" */
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    old_tag = ph->tag;
    morph_snap(c, &snap);
    CHECK(chimera_transition(c, "a\xc9\xaa") == CHIMERA_OK);   /* "aɪ" */
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 1 && ph->is_vowel == 1 && ph->dip == 1);
    CHECK(ch_phoneme_resolve(&c->tab, "a\xc9\xaa", &ref) == 1 && ref.valid && ph->vow == ref.vow
          && ph->vow2 == ref.vow2);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));
    {
        int first_ok = 0, second_ok = 0, breath_ok = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            if ((uint32_t)g->tag != ph->tag)
                continue;
            if (g->targets[CH_BREATH] == g->targets[CH_BREATH]) {
                breath_ok = (double)g->t1 == (double)ph->hold_end;
                continue;
            }
            if ((double)g->t1 < (double)ph->hold_end - 0.05) {
                first_ok = 1;   /* the finite first component */
                for (k = 0; k < CH_NARTIC; k++)
                    if (!req(g->targets[k], ref.vow->t[k]))
                        first_ok = 0;
            } else {
                second_ok = 1;   /* the sustaining second component */
                for (k = 0; k < CH_NARTIC; k++)
                    if (!req(g->targets[k], ref.vow2->t[k]))
                        second_ok = 0;
            }
        }
        CHECK(first_ok && second_ok && breath_ok);
    }
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 110, 4410) > 0.003);
    chimera_destroy(c);

    /* --- into a tap: sounds within its intrinsic span, ends, hands over anyway --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;
    CHECK(chimera_transition(c, "\xc9\xbe") == CHIMERA_OK);   /* "ɾ" */
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 1 && ph->sustainable == 0 && ph->manner == CH_M_TAP);
    CHECK(ch_phoneme_resolve(&c->tab, "\xc9\xbe", &ref) == 1 && ref.valid && ph->def == ref.def);
    CHECK((double)ph->tap_end == (double)ctl->clock + (double)ref.def->dur + 0.09);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);   /* through the tap's span */
    CHECK(buf_all_finite(g_buf, 8820));
    CHECK(buf_max_abs(g_buf, 8820) > 1e-4);
    CHECK(chimera_is_started(c) == 0);   /* the tap ended intrinsically */
    CHECK(ph->active == 1);              /* but the phoneme slot is still open */
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* hands over anyway */
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 2 && ph->sustainable == 1);
    chimera_destroy(c);

    /* --- invalid symbols: every scrap of state untouched --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;
    morph_snap(c, &snap);
    for (k = 0; k < CH_NARTIC; k++) {
        x_snap[k] = ctl->x[k];
        v_snap[k] = ctl->v[k];
    }
    CHECK(chimera_transition(c, "zz") == CHIMERA_ERR_INVALID);
    CHECK(chimera_transition(c, "") == CHIMERA_ERR_INVALID);
    CHECK(chimera_transition(c, NULL) == CHIMERA_ERR_INVALID);
    CHECK(chimera_transition(NULL, "\xc9\x91") == CHIMERA_ERR_INVALID);
    CHECK(chimera_is_started(c) == 1);   /* untouched: still the old phoneme */
    CHECK(ph->tag == old_tag);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));
    CHECK(score_timing_equal(&snap, &after));   /* not even a ramp-out happened */
    CHECK(phon_state_equal(&snap, &after));
    {
        int same = 1;
        for (i = 0; i < ctl->score.n; i++)
            if (memcmp(ctl->score.g[i].targets, snap.score[i].targets, sizeof snap.score[i].targets) != 0)
                same = 0;
        CHECK(same);
    }
    av_ok = 1;
    for (k = 0; k < CH_NARTIC; k++)
        if (ctl->x[k] != x_snap[k] || ctl->v[k] != v_snap[k])
            av_ok = 0;
    CHECK(av_ok);
    chimera_destroy(c);

    /* --- with no phoneme active it is exactly chimera_start: fresh, and again
     *     after a stop, byte-identical audio to a started instance --- */
    c = chimera_create();
    c2 = chimera_create();
    CHECK(c != NULL);
    CHECK(c2 != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* nothing open yet */
    CHECK(chimera_start(c2, "\xc9\x91") == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == 1);   /* the first tag, as a start would take */
    ok = chimera_render(c, g_buf, 4410) == CHIMERA_OK && chimera_render(c2, g_buf2, 4410) == CHIMERA_OK;
    CHECK(ok);
    CHECK(memcmp(g_buf, g_buf2, 4410 * (int)sizeof(float)) == 0);
    chimera_stop(c);
    chimera_stop(c2);
    ok = chimera_render(c, g_buf, 64) == CHIMERA_OK && chimera_render(c2, g_buf2, 64) == CHIMERA_OK;
    CHECK(ok);   /* both tails in flight, identical */
    CHECK(chimera_transition(c, "i") == CHIMERA_OK);   /* inactive again: still start-like */
    CHECK(chimera_start(c2, "i") == CHIMERA_OK);
    ok = chimera_render(c, g_buf, 4410) == CHIMERA_OK && chimera_render(c2, g_buf2, 4410) == CHIMERA_OK;
    CHECK(ok);
    CHECK(memcmp(g_buf, g_buf2, 4410 * (int)sizeof(float)) == 0);
    chimera_destroy(c);
    chimera_destroy(c2);

    /* --- a body change after a transition retargets the new phoneme in place --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "\xc9\x91") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(chimera_transition(c, "i") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    morph_snap(c, &snap);
    CHECK(chimera_set_body(c, CHIMERA_BODY_CHILD) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);   /* the transitioned note keeps sounding */
    CHECK(ch_phoneme_resolve(&c->tab, "i", &ref) == 1 && ref.valid && ph->vow == ref.vow
          && ph->tab == &c->tab);   /* the rows re-pointed by IPA, as any phoneme's */
    morph_snap(c, &after);
    CHECK(score_timing_equal(&snap, &after));
    CHECK(phon_state_equal(&snap, &after));
    CHECK(audio_state_equal(&snap, &after));
    {
        int vow_ok = 0, breath_kept = 0;
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            if ((uint32_t)g->tag != ph->tag)
                continue;
            if (g->targets[CH_BREATH] == g->targets[CH_BREATH])
                breath_kept = g->targets[CH_BREATH] == 1.0;
            else {
                vow_ok = 1;
                for (k = 0; k < CH_NARTIC; k++)
                    if (!req(g->targets[k], ref.vow->t[k]))
                        vow_ok = 0;
            }
        }
        CHECK(vow_ok && breath_kept);   /* the transition-installed gestures re-target */
    }
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205) && buf_rms(g_buf, 110, 2205) > 0.003);
    chimera_destroy(c);
}

/* ------------------------------------------------------------------ sequencing --- */

/* the release behaviour's abduction puffs (the aspirated .36 burst, or the short
 * .22 one) laid at an exact release clock under a given tag */
static int count_puff(const ch_control_t *ctl, uint32_t tag, double t0, double target)
{
    int i, n = 0;
    for (i = 0; i < ctl->score.n; i++) {
        const ch_gesture_t *g = &ctl->score.g[i];
        if ((uint32_t)g->tag == tag && g->targets[CH_ABDUCTION] == g->targets[CH_ABDUCTION]
            && (double)g->targets[CH_ABDUCTION] == target && (double)g->t0 == t0)
            n++;
    }
    return n;
}

/* the first such gesture, or NULL */
static const ch_gesture_t *find_puff(const ch_control_t *ctl, uint32_t tag, double t0, double target)
{
    int i;
    for (i = 0; i < ctl->score.n; i++) {
        const ch_gesture_t *g = &ctl->score.g[i];
        if ((uint32_t)g->tag == tag && g->targets[CH_ABDUCTION] == g->targets[CH_ABDUCTION]
            && (double)g->targets[CH_ABDUCTION] == target && (double)g->t0 == t0)
            return g;
    }
    return NULL;
}

/* 130 checks — phoneme sequencing across transitions: the outgoing stop/affricate
 * releases at EVERY live handover under its own tag (an upstream adaptation — the
 * weak consonant-boundary burst and the always-scheduled affricate release). k->vowel
 * emits exactly one OLD-tag aspirated .36 release at the handover clock; s->k->vowel
 * de-aspirates to the short unaspirated .22 release (the one-bit previous-was-s
 * history, checked across transitions, and untouched by a mid-chain invalid symbol);
 * k->t stop-to-stop takes the same weak .22 release, never the full .36; tʃ->vowel
 * and tʃ->k play the affricate's fricative release under its old tag; a fresh
 * chimera_start clears the history (the retriggered stop re-aspirates into the
 * vowel); a body morph inside s->k->vowel keeps the context; a tap's expiry clears
 * the history (s->tap->k->vowel re-aspirates); and a bounded rapid chain (~20
 * transitions/s for ~1 s) stays finite with nothing dropped — only its final history
 * value is asserted there, the dedicated cases proving the intermediate tracking.
 * Internal headers inspect the score/state. */
static void scenario_phoneme_sequencing(void)
{
    morph_snap_t snap, after;
    const ch_gesture_t *p;
    Chimera *c;
    ch_control_t *ctl;
    ch_phoneme_state_t *ph;
    uint32_t old_tag, tag_k;
    double hc, stop_clock;

    /* --- k -> vowel: the outgoing stop aspirates under its OLD tag at the handover --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "k") == CHIMERA_OK);
    CHECK(ph->previous_was_s == 0);   /* a fresh start clears the history */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 1);
    CHECK(ph->previous_was_s == 0);   /* re-derived from the outgoing k */
    CHECK(count_puff(ctl, old_tag, hc, 0.36) == 1);   /* exactly one old-tag release */
    CHECK(count_puff(ctl, old_tag, hc, 0.22) == 0);
    p = find_puff(ctl, old_tag, hc, 0.36);
    CHECK(p != NULL);
    CHECK(fabs((double)p->t1 - hc - 0.02) < 1e-9);   /* the .02 VOT */
    CHECK(fabs((double)p->ramp_in - 0.035) < 1e-9 && fabs((double)p->ramp_out - 0.045) < 1e-9);
    CHECK(count_puff(ctl, ph->tag, hc, 0.36) == 0);   /* nothing on the new tag */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.003);
    chimera_destroy(c);

    /* --- s -> k -> vowel: the history de-aspirates the handover release --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "s") == CHIMERA_OK);
    CHECK(ph->previous_was_s == 0);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;   /* s's tag */
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "k") == CHIMERA_OK);   /* the outgoing s has no release */
    tag_k = ph->tag;
    CHECK(tag_k == old_tag + 1);
    CHECK(ph->previous_was_s == 1);   /* derived from the outgoing s */
    /* an invalid symbol mid-chain: rejected, the history untouched */
    morph_snap(c, &snap);
    CHECK(chimera_transition(c, "zz") == CHIMERA_ERR_INVALID);
    CHECK(ph->previous_was_s == 1);
    morph_snap(c, &after);
    CHECK(phon_state_equal(&snap, &after));   /* (the comparator now covers the history) */
    CHECK(count_puff(ctl, old_tag, hc, 0.36) == 0 && count_puff(ctl, old_tag, hc, 0.22) == 0);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(ph->tag == tag_k + 1);
    CHECK(ph->previous_was_s == 0);   /* re-derived from the outgoing k */
    CHECK(count_puff(ctl, tag_k, hc, 0.22) == 1);   /* the short unaspirated release */
    p = find_puff(ctl, tag_k, hc, 0.22);
    CHECK(p != NULL);
    CHECK(fabs((double)p->t1 - hc - 0.005) < 1e-9);   /* the .005 short VOT */
    CHECK(fabs((double)p->ramp_in - 0.02) < 1e-9 && fabs((double)p->ramp_out - 0.02) < 1e-9);
    CHECK(count_puff(ctl, tag_k, hc, 0.36) == 0);   /* not the aspirated burst */
    CHECK(count_puff(ctl, ph->tag, hc, 0.22) == 0 && count_puff(ctl, ph->tag, hc, 0.36) == 0);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.003);
    chimera_destroy(c);

    /* --- k -> t: stop-to-stop hands over with the weak unaspirated release --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "k") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "t") == CHIMERA_OK);
    CHECK(count_puff(ctl, old_tag, hc, 0.22) == 1);   /* the weak release, old tag */
    p = find_puff(ctl, old_tag, hc, 0.22);
    CHECK(p != NULL);
    CHECK(fabs((double)p->t1 - hc - 0.005) < 1e-9);   /* the short .005 VOT */
    CHECK(fabs((double)p->ramp_in - 0.02) < 1e-9 && fabs((double)p->ramp_out - 0.02) < 1e-9);
    CHECK(count_puff(ctl, old_tag, hc, 0.36) == 0);   /* never full aspiration here */
    CHECK(chimera_is_started(c) == 1);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205));
    chimera_destroy(c);

    /* --- tʃ -> vowel: the affricate's fricative release under its old tag --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "t\xca\x83") == CHIMERA_OK);   /* "tʃ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "u") == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 1 && ph->is_vowel == 1);
    p = find_puff(ctl, old_tag, hc + 0.008, 0.3);   /* the affricate's abduction puff */
    CHECK(p != NULL);
    CHECK(fabs((double)p->t1 - hc - 0.07) < 1e-9);   /* over the .07 release window */
    {
        ch_phoneme_ref_t rel;
        int i, rel_oral = 0;
        CHECK(ch_phoneme_resolve(&c->tab, "\xca\x83", &rel) == 1 && rel.valid
              && rel.def != 0);   /* the release fricative ʃ */
        for (i = 0; i < ctl->score.n; i++) {
            const ch_gesture_t *g = &ctl->score.g[i];
            int k, matches = 0;
            if ((uint32_t)g->tag != old_tag)
                continue;
            if (g->targets[CH_ABDUCTION] == g->targets[CH_ABDUCTION])
                continue;   /* the .3 puff, checked above */
            if (fabs((double)g->t0 - hc) > 1e-9 || fabs((double)g->t1 - hc - 0.07) > 1e-9)
                continue;   /* the release window's oral gestures */
            for (k = 0; k < CH_NARTIC; k++)
                if (g->targets[k] == g->targets[k] && req(g->targets[k], rel.def->t[k]))
                    matches++;
            if (matches >= 1)
                rel_oral++;
        }
        CHECK(rel_oral >= 1);   /* the ʃ release gestures laid under the old tag */
    }
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.003);
    chimera_destroy(c);

    /* --- tʃ -> k: the affricate releases intrinsically even into a closure --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "t\xca\x83") == CHIMERA_OK);   /* "tʃ" */
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    old_tag = ph->tag;
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "k") == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 1);
    CHECK(ph->tag == old_tag + 1);
    p = find_puff(ctl, old_tag, hc + 0.008, 0.3);   /* the affricate's abduction puff */
    CHECK(p != NULL);
    CHECK(fabs((double)p->t1 - hc - 0.07) < 1e-9);   /* over the .07 release window */
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205));
    chimera_destroy(c);

    /* --- a fresh chimera_start clears the history: s -> k, retrigger k, aspirates --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "s") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(chimera_transition(c, "k") == CHIMERA_OK);
    tag_k = ph->tag;
    CHECK(ph->previous_was_s == 1);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    stop_clock = (double)ctl->clock;
    CHECK(chimera_start(c, "k") == CHIMERA_OK);   /* the retrigger */
    CHECK(count_puff(ctl, tag_k, stop_clock, 0.36) == 1);   /* the note-off release */
    CHECK(ph->previous_was_s == 0);   /* cleared by the fresh start */
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);   /* the retriggered k holds */
    hc = (double)ctl->clock;
    old_tag = ph->tag;
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(count_puff(ctl, old_tag, hc, 0.36) == 1);   /* aspirated again */
    CHECK(count_puff(ctl, old_tag, hc, 0.22) == 0);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205));
    chimera_destroy(c);

    /* --- a body morph inside s -> k -> vowel keeps the continuous-play context --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "s") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(chimera_transition(c, "k") == CHIMERA_OK);
    tag_k = ph->tag;
    CHECK(ph->previous_was_s == 1);
    morph_snap(c, &snap);
    CHECK(chimera_set_body(c, CHIMERA_BODY_FEMALE) == CHIMERA_OK);   /* a seamless morph */
    CHECK(chimera_is_started(c) == 1);
    morph_snap(c, &after);
    CHECK(audio_state_equal(&snap, &after));   /* the morph resets nothing */
    CHECK(ph->previous_was_s == 1);   /* the history survived the morph */
    CHECK(ph->tab == &c->tab);   /* the rows re-pointed, as any morph does */
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205));
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(count_puff(ctl, tag_k, hc, 0.22) == 1);   /* still unaspirated */
    CHECK(count_puff(ctl, tag_k, hc, 0.36) == 0);
    CHECK(chimera_render(c, g_buf, 4410) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 4410) && buf_rms(g_buf, 220, 4410) > 0.003);
    chimera_destroy(c);

    /* --- s -> tap -> k -> vowel: the tap's expiry ends the chain (the tick clears
     *     the history), the dead-tap handover emits no tap release, and the
     *     k -> vowel release re-aspirates --- */
    c = chimera_create();
    CHECK(c != NULL);
    ctl = &c->ctrl;
    ph = &c->phon;
    CHECK(chimera_start(c, "s") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(chimera_transition(c, "\xc9\xbe") == CHIMERA_OK);   /* "ɾ" */
    tag_k = ph->tag;
    CHECK(ph->previous_was_s == 1);   /* the s history rides into the sounding tap */
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);   /* beyond the tap's span */
    CHECK(chimera_is_started(c) == 0);   /* the tap expired */
    CHECK(ph->previous_was_s == 0);   /* the expiry cleared the history (the tick) */
    hc = (double)ctl->clock;
    CHECK(chimera_transition(c, "k") == CHIMERA_OK);   /* the dead-tap handover */
    CHECK(ph->tag == tag_k + 1);
    CHECK(count_puff(ctl, tag_k, hc, 0.22) == 0 && count_puff(ctl, tag_k, hc, 0.36) == 0);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    hc = (double)ctl->clock;
    old_tag = ph->tag;
    CHECK(chimera_transition(c, "\xc9\x91") == CHIMERA_OK);   /* "ɑ" */
    CHECK(count_puff(ctl, old_tag, hc, 0.36) == 1);   /* full aspiration: not suppressed */
    CHECK(count_puff(ctl, old_tag, hc, 0.22) == 0);
    CHECK(chimera_render(c, g_buf, 2205) == CHIMERA_OK);
    CHECK(buf_all_finite(g_buf, 2205));
    chimera_destroy(c);

    /* --- a bounded rapid chain: ~20 transitions/s for ~1 s stays finite, drops nothing --- */
    {
        static const char *const CHAIN[] = {
            "\xc9\x91", "k", "i", "t", "u", "s", "o", "m", "\xc9\x9b",
            "t\xca\x83", "a", "n", "i", "p", "u", "f", "o", "l", "\xc3\xa6",
            "g", "i",
        };
        const int CHAIN_N = (int)(sizeof CHAIN / sizeof CHAIN[0]);
        Chimera *cc = chimera_create();
        ch_control_t *ctl2;
        ch_phoneme_state_t *ph2;
        int j, ok_all = 1;
        CHECK(cc != NULL);
        CHECK(CHAIN_N == 21);   /* 1 start + 20 transitions over the ~1 s chain */
        CHECK(CHAIN_N * 2205 <= MAX_FRAMES);
        ctl2 = &cc->ctrl;
        ph2 = &cc->phon;
        for (j = 0; j < CHAIN_N; j++) {
            int rc = j == 0 ? chimera_start(cc, CHAIN[j]) : chimera_transition(cc, CHAIN[j]);
            if (rc != CHIMERA_OK || chimera_render(cc, g_buf + j * 2205, 2205) != CHIMERA_OK)
                ok_all = 0;
        }
        CHECK(ok_all);
        CHECK(buf_all_finite(g_buf, CHAIN_N * 2205));
        CHECK(ctl2->score.dropped == 0);   /* the score held every gesture */
        CHECK(chimera_is_started(cc) == 1);
        CHECK(ph2->previous_was_s == 0);   /* the final link's re-derived value (the
                                            * dedicated cases above prove the
                                            * intermediate tracking) */
        chimera_destroy(cc);
    }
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

/* 1489 checks — the canonical 99-entry phoneme catalog (chimera_phoneme_*): the
 * exact shared table (IPA / X-SAMPA / base ARPAbet / the original one-letter
 * ARPAbet byte / the canonical phoneme ID per index, transcribed independently
 * of the engine's copy), every column unique and every X-SAMPA pure printable
 * ASCII, the entry set DERIVED from the actual male consonant/vowel/expand
 * tables (a bijection: the catalog can neither omit a supported form nor carry
 * a junk entry), the resolver agreeing with the ARPAbet column row-for-row (no
 * second inventory), the reverse lookups (canonical IPA, base ARPAbet spelling,
 * one-letter ARPAbet byte, canonical phoneme ID and the two stressed remaps),
 * the NRPN dictionary constants pinned (127: the payload is the SHIFTED
 * canonical index + 1 — 1..99, with 0 unused and never a phoneme; 76: the payload is the one-letter byte — the canonical-ID
 * column is AU/internal identity only and never a wire value), and the old
 * ARPAbet wrappers matching the first 39 entries exactly — with every
 * out-of-range index and every unknown byte, text or ID rejected. No engine
 * instance; runs in milliseconds. */
static void scenario_catalog99(void)
{
    /* the shared canonical order/mapping (engine/include/chimera.h's catalog
     * section), kept independent of the engine's own table */
    static const struct {
        const char *ipa, *xsampa, *arpabet;   /* arpabet: 0 for an IPA-only form */
        int32_t value;   /* the original one-letter ARPAbet byte, or -1 for 39..98 */
        int32_t id;      /* the canonical phoneme ID (positive: IPA number;
                          * negative: an unnumbered composite — never on the wire) */
    } CANON[] = {
        {"\xc9\x91", "A", "AA", 'a', 305},   /* ɑ */
        {"\xc3\xa6", "{", "AE", '@', 325},   /* æ */
        {"\xca\x8c", "V", "AH", 'A', 314},   /* ʌ */
        {"\xc9\x94", "O", "AO", 'c', 306},   /* ɔ */
        {"a\xca\x8a", "aU", "AW", 'W', -2},   /* aʊ */
        {"a\xc9\xaa", "aI", "AY", 'Y', -1},   /* aɪ */
        {"\xc9\x9b", "E", "EH", 'E', 303},   /* ɛ */
        {"\xc9\x9d", "3`", "ER", 'R', -6},   /* ɝ */
        {"e\xc9\xaa", "eI", "EY", 'e', -4},   /* eɪ */
        {"\xc9\xaa", "I", "IH", 'I', 319},   /* ɪ */
        {"i", "i", "IY", 'i', 301},
        {"o\xca\x8a", "oU", "OW", 'o', -5},   /* oʊ */
        {"\xc9\x94\xc9\xaa", "OI", "OY", 'O', -3},   /* ɔɪ */
        {"\xca\x8a", "U", "UH", 'U', 321},   /* ʊ */
        {"u", "u", "UW", 'u', 308},
        {"b", "b", "B", 'b', 102},
        {"t\xca\x83", "tS", "CH", 'C', -103},   /* tʃ */
        {"d", "d", "D", 'd', 104},
        {"\xc3\xb0", "D", "DH", 'D', 131},   /* ð */
        {"f", "f", "F", 'f', 128},
        {"g", "g", "G", 'g', 110},
        {"h", "h", "HH", 'h', 146},
        {"d\xca\x92", "dZ", "JH", 'J', -104},   /* dʒ */
        {"k", "k", "K", 'k', 109},
        {"l", "l", "L", 'l', 155},
        {"m", "m", "M", 'm', 114},
        {"n", "n", "N", 'n', 116},
        {"\xc5\x8b", "N", "NG", 'G', 119},   /* ŋ */
        {"p", "p", "P", 'p', 101},
        {"\xc9\xb9", "r\\", "R", 'r', 151},   /* ɹ */
        {"s", "s", "S", 's', 132},
        {"\xca\x83", "S", "SH", 'S', 134},   /* ʃ */
        {"t", "t", "T", 't', 103},
        {"\xce\xb8", "T", "TH", 'T', 130},   /* θ */
        {"v", "v", "V", 'v', 129},
        {"w", "w", "W", 'w', 170},
        {"j", "j", "Y", 'y', 153},
        {"z", "z", "Z", 'z', 133},
        {"\xca\x92", "Z", "ZH", 'Z', 135},   /* ʒ */
        {"\xca\x88", "t`", 0, -1, 105},   /* ʈ */
        {"\xc9\x96", "d`", 0, -1, 106},   /* ɖ */
        {"c", "c", 0, -1, 107},
        {"\xc9\x9f", "J\\", 0, -1, 108},   /* ɟ */
        {"q", "q", 0, -1, 111},
        {"\xc9\xa2", "G\\", 0, -1, 112},   /* ɢ */
        {"\xca\x94", "?", 0, -1, 113},   /* ʔ */
        {"\xc9\xb1", "F", 0, -1, 115},   /* ɱ */
        {"\xc9\xb3", "n`", 0, -1, 117},   /* ɳ */
        {"\xc9\xb2", "J", 0, -1, 118},   /* ɲ */
        {"\xc9\xb4", "N\\", 0, -1, 120},   /* ɴ */
        {"\xc9\xb8", "p\\", 0, -1, 126},   /* ɸ */
        {"\xce\xb2", "B", 0, -1, 127},   /* β */
        {"\xca\x82", "s`", 0, -1, 136},   /* ʂ */
        {"\xca\x90", "z`", 0, -1, 137},   /* ʐ */
        {"\xc3\xa7", "C", 0, -1, 138},   /* ç */
        {"\xca\x9d", "j\\", 0, -1, 139},   /* ʝ */
        {"x", "x", 0, -1, 140},
        {"\xc9\xa3", "G", 0, -1, 141},   /* ɣ */
        {"\xcf\x87", "X", 0, -1, 142},   /* χ */
        {"\xca\x81", "R", 0, -1, 143},   /* ʁ */
        {"\xc4\xa7", "X\\", 0, -1, 144},   /* ħ */
        {"\xca\x95", "?\\", 0, -1, 145},   /* ʕ */
        {"\xc9\xa6", "h\\", 0, -1, 147},   /* ɦ */
        {"\xc9\xac", "K", 0, -1, 148},   /* ɬ */
        {"\xc9\xae", "K\\", 0, -1, 149},   /* ɮ */
        {"ts", "ts", 0, -1, -101},
        {"dz", "dz", 0, -1, -102},
        {"\xc9\x95", "s\\", 0, -1, 182},   /* ɕ */
        {"\xca\x91", "z\\", 0, -1, 183},   /* ʑ */
        {"t\xc9\x95", "ts\\", 0, -1, -105},   /* tɕ */
        {"d\xca\x91", "dz\\", 0, -1, -106},   /* dʑ */
        {"t\xca\x82", "ts`", 0, -1, -107},   /* tʂ */
        {"d\xca\x90", "dz`", 0, -1, -108},   /* dʐ */
        {"pf", "pf", 0, -1, -109},
        {"\xca\x8b", "P", 0, -1, 150},   /* ʋ */
        {"\xc9\xbb", "r\\`", 0, -1, 152},   /* ɻ */
        {"\xc9\xa5", "H", 0, -1, 171},   /* ɥ */
        {"\xc9\xb0", "M\\", 0, -1, 154},   /* ɰ */
        {"\xc9\xab", "5", 0, -1, 209},   /* ɫ */
        {"\xc9\xad", "l`", 0, -1, 156},   /* ɭ */
        {"\xca\x8e", "L", 0, -1, 157},   /* ʎ */
        {"\xc9\xbe", "4", 0, -1, 124},   /* ɾ */
        {"\xc9\xbd", "r`", 0, -1, 125},   /* ɽ */
        {"r", "r", 0, -1, 122},
        {"\xca\x80", "R\\", 0, -1, 123},   /* ʀ */
        {"\xca\x99", "B\\", 0, -1, 121},   /* ʙ */
        {"a", "a", 0, -1, 304},
        {"e", "e", 0, -1, 302},
        {"o", "o", 0, -1, 307},
        {"y", "y", 0, -1, 309},
        {"\xc3\xb8", "2", 0, -1, 310},   /* ø */
        {"\xc5\x93", "9", 0, -1, 311},   /* œ */
        {"\xc9\x90", "6", 0, -1, 324},   /* ɐ */
        {"\xc9\x92", "Q", 0, -1, 313},   /* ɒ */
        {"\xc9\x99", "@", 0, -1, 322},   /* ə */
        {"\xc9\xa4", "7", 0, -1, 315},   /* ɤ */
        {"\xc9\xa8", "1", 0, -1, 317},   /* ɨ */
        {"\xc9\xaf", "M", 0, -1, 316},   /* ɯ */
        {"\xc9\x9a", "@`", 0, -1, 327},   /* ɚ */
    };
    const ch_phon_tab_t *tab = ch_phoneme_tab(0);
    uint8_t seen[99] = {0};
    uint32_t n, i, j, k, e;
    int32_t idx;
    int dup;

    n = chimera_phoneme_count();
    CHECK(n == 99);
    CHECK(n == (uint32_t)(tab->n_phon + tab->n_vow) + ch_phoneme_expand_count());
    /* the pronunciation NRPN's dictionary selectors, pinned (the IPA dictionary
     * carries the SHIFTED payload — the canonical index + 1, 1..count, with the
     * value 0 unused/invalid and never a phoneme — so the top shifted value
     * (99) still fits the 7-bit range) */
    CHECK(CHIMERA_NRPN_DICTIONARY_IPA == 127);
    CHECK(CHIMERA_NRPN_DICTIONARY_ARPABET == 76);
    CHECK(n <= 127);
    /* every entry: the exact shared row, accepted by the resolver, reversible by
     * symbol, by its one-letter ARPAbet byte and by its canonical ID (8 checks
     * per entry, uniformly) */
    for (i = 0; i < n; i++) {
        const char *ipa = chimera_phoneme_ipa(i);
        const char *xs = chimera_phoneme_xsampa(i);
        const char *arpa = chimera_phoneme_arpabet(i);
        CHECK(ipa != NULL && strcmp(ipa, CANON[i].ipa) == 0);
        CHECK(xs != NULL && strcmp(xs, CANON[i].xsampa) == 0);
        CHECK(ipa[0] != '\0' && xs[0] != '\0');
        if (CANON[i].arpabet)
            CHECK(arpa != NULL && strcmp(arpa, CANON[i].arpabet) == 0);
        else
            CHECK(arpa == NULL);   /* the IPA-only forms carry no ARPAbet spelling */
        CHECK(chimera_phoneme_arpabet_value(i) == CANON[i].value);
        CHECK(chimera_phoneme_id(i) == CANON[i].id);
        CHECK(chimera_phoneme_index(CANON[i].ipa) == (int32_t)i);
        CHECK(chimera_phoneme_valid(CANON[i].ipa) == 1);
    }
    /* the whole columns: unique IPAs, unique X-SAMPAs, X-SAMPA pure
     * printable ASCII (raylib's default font), the ARPAbet column uppercase
     * ASCII and exactly the first 39 rows */
    dup = 0;
    for (i = 0; i < n; i++)
        for (j = i + 1; j < n; j++)
            if (strcmp(CANON[i].ipa, CANON[j].ipa) == 0)
                dup = 1;
    CHECK(dup == 0);   /* (the pinned table is unique; the engine's copy matched it) */
    {
        int dupx = 0, dupa = 0, bad_ascii = 0, bad_arpa = 0, extra_arpa = 0;
        for (i = 0; i < n; i++) {
            const char *xs = chimera_phoneme_xsampa(i);
            const char *arpa = chimera_phoneme_arpabet(i);
            for (j = 0; xs[j]; j++)
                if (xs[j] < 0x20 || xs[j] > 0x7e)
                    bad_ascii = 1;
            for (j = 0; j < i; j++)
                if (strcmp(xs, chimera_phoneme_xsampa(j)) == 0)
                    dupx = 1;
            if (i < 39) {
                if (!arpa)
                    bad_arpa = 1;
                else
                    for (j = 0; arpa[j]; j++)
                        if (arpa[j] < 'A' || arpa[j] > 'Z')
                            bad_arpa = 1;
                for (j = 0; j < i; j++)
                    if (strcmp(arpa, chimera_phoneme_arpabet(j)) == 0)
                        dupa = 1;
            } else if (arpa != NULL) {
                extra_arpa = 1;
            }
        }
        CHECK(dupx == 0);
        CHECK(bad_ascii == 0);
        CHECK(bad_arpa == 0 && dupa == 0);
        CHECK(extra_arpa == 0);
    }
    /* the entry set, DERIVED from the actual male tables: every consonant row,
     * every vowel row and every expansion form appears in the catalog exactly
     * once, and nothing else does (99 sources, 99 entries, seen[] the bijection) */
    for (k = 0; k < (uint32_t)tab->n_phon; k++) {
        idx = chimera_phoneme_index(tab->phon[k].ipa);
        CHECK(idx >= 0 && idx < (int32_t)n);
        CHECK(strcmp(chimera_phoneme_ipa((uint32_t)idx), tab->phon[k].ipa) == 0);
        seen[idx] = 1;
    }
    for (k = 0; k < (uint32_t)tab->n_vow; k++) {
        idx = chimera_phoneme_index(tab->vow[k].ipa);
        CHECK(idx >= 0 && idx < (int32_t)n);
        CHECK(strcmp(chimera_phoneme_ipa((uint32_t)idx), tab->vow[k].ipa) == 0);
        seen[idx] = 1;
    }
    for (e = 0; e < ch_phoneme_expand_count(); e++) {
        idx = chimera_phoneme_index(ch_phoneme_expand_ipa(e));
        CHECK(idx >= 0 && idx < (int32_t)n);
        CHECK(strcmp(chimera_phoneme_ipa((uint32_t)idx), ch_phoneme_expand_ipa(e)) == 0);
        seen[idx] = 1;
    }
    for (i = 0; i < n; i++)
        CHECK(seen[i] == 1);
    /* the resolver agrees with the ARPAbet column row-for-row (resolving the
     * spelling and the canonical IPA yields the same calibrated rows) */
    for (i = 0; i < 39; i++) {
        ch_phoneme_ref_t ra, rb;
        CHECK(chimera_phoneme_arpabet(i) != NULL);
        CHECK(ch_phoneme_resolve(tab, chimera_phoneme_arpabet(i), &ra) == 1 && ra.valid);
        CHECK(ch_phoneme_resolve(tab, chimera_phoneme_ipa(i), &rb) == 1 && rb.valid);
        CHECK(ra.def == rb.def && ra.vow == rb.vow && ra.vow2 == rb.vow2);
    }
    /* the old wrappers are exactly the catalog's first 39 entries */
    CHECK(chimera_arpabet_count() == 39);
    CHECK(strcmp(chimera_arpabet_symbol(0), "AA") == 0);
    CHECK(strcmp(chimera_arpabet_symbol(38), "ZH") == 0);
    CHECK(chimera_arpabet_symbol(39) == NULL);
    for (i = 0; i < 39; i++)
        CHECK(strcmp(chimera_arpabet_symbol(i), chimera_phoneme_arpabet(i)) == 0);
    /* the original case-sensitive one-letter ARPAbet table and its exact
     * reverse (the ARPABET dictionary's NRPN payload): every byte round-trips
     * to its canonical index — a duplicated byte could not satisfy both this
     * and the per-entry pins above */
    for (i = 0; i < 39; i++)
        CHECK(chimera_phoneme_index_for_arpabet_value((uint32_t)CANON[i].value) == (int32_t)i);
    /* the canonical-ID column: its own nonzero/unique/reverse contract, kept
     * separate from the NRPN wire values above (the IDs never travel the
     * pronunciation NRPN; the dictionary payloads stay index+1/byte) */
    {
        int zero_id = 0, dup_id = 0;
        for (i = 0; i < n; i++) {
            if (CANON[i].id == 0)
                zero_id = 1;   /* 0 is the "invalid" ID: no valid row carries it */
            for (j = 0; j < i; j++)
                if (CANON[i].id == CANON[j].id)
                    dup_id = 1;
        }
        CHECK(zero_id == 0);
        CHECK(dup_id == 0);
        /* every ID round-trips to its canonical index (a duplicated ID could not
         * satisfy both this and the per-entry pins above) */
        for (i = 0; i < n; i++)
            CHECK(chimera_phoneme_index_for_id(CANON[i].id) == (int32_t)i);
    }
    /* stressed spellings resolve to their rows (never to a label): the resolver's
     * two remaps, pinned by the shared order */
    CHECK(chimera_phoneme_index("AH0") == 94);   /* schwa "ə" */
    CHECK(chimera_phoneme_index("ER0") == 98);   /* r-coloured schwa "ɚ" */
    CHECK(chimera_phoneme_index("AY1") == 5);
    CHECK(chimera_phoneme_index("AH2") == 2);
    CHECK(chimera_phoneme_index("AH") == 2);
    CHECK(chimera_phoneme_index("ER") == 7);
    CHECK(chimera_phoneme_index("AA") == 0);
    CHECK(chimera_phoneme_index("ZH") == 38);
    /* unknown text: -1, never a wrapped index */
    CHECK(chimera_phoneme_index(NULL) == -1);
    CHECK(chimera_phoneme_index("") == -1);
    CHECK(chimera_phoneme_index("zz") == -1);
    CHECK(chimera_phoneme_index("QQ") == -1);
    CHECK(chimera_phoneme_index("aa") == -1);   /* spellings are case-exact */
    CHECK(chimera_phoneme_index("a1") == -1);
    CHECK(chimera_phoneme_index("ts1") == -1);  /* a digit on a non-ARPAbet name */
    CHECK(chimera_phoneme_index("aaaaaaaaaaaaaaaa") == -1);   /* 16 chars: too long */
    /* out-of-range indices: NULL strings, -1 values */
    CHECK(chimera_phoneme_ipa(n) == NULL);
    CHECK(chimera_phoneme_ipa(n + 7) == NULL);
    CHECK(chimera_phoneme_ipa(UINT32_MAX) == NULL);
    CHECK(chimera_phoneme_xsampa(n) == NULL);
    CHECK(chimera_phoneme_xsampa(n + 7) == NULL);
    CHECK(chimera_phoneme_xsampa(UINT32_MAX) == NULL);
    CHECK(chimera_phoneme_arpabet(n) == NULL);
    CHECK(chimera_phoneme_arpabet(n + 7) == NULL);
    CHECK(chimera_phoneme_arpabet(UINT32_MAX) == NULL);
    CHECK(chimera_phoneme_arpabet_value(n) == -1);
    CHECK(chimera_phoneme_arpabet_value(n + 7) == -1);
    CHECK(chimera_phoneme_arpabet_value(UINT32_MAX) == -1);
    CHECK(chimera_phoneme_id(n) == 0);
    CHECK(chimera_phoneme_id(n + 7) == 0);
    CHECK(chimera_phoneme_id(UINT32_MAX) == 0);
    /* unknown one-letter bytes: -1 (the table is case-exact and 7-bit — 'q'/'Q'
     * are unused, and everything past the 7-bit boundary is rejected) */
    CHECK(chimera_phoneme_index_for_arpabet_value(0) == -1);
    CHECK(chimera_phoneme_index_for_arpabet_value(1) == -1);
    CHECK(chimera_phoneme_index_for_arpabet_value('q') == -1);
    CHECK(chimera_phoneme_index_for_arpabet_value('Q') == -1);
    CHECK(chimera_phoneme_index_for_arpabet_value(127) == -1);
    CHECK(chimera_phoneme_index_for_arpabet_value(128) == -1);
    CHECK(chimera_phoneme_index_for_arpabet_value(UINT32_MAX) == -1);
    /* unknown canonical IDs: -1 — 0 itself ("invalid"), unused negatives on both
     * sides of the two negative bands, unused positives across the ID ranges,
     * and the int32 extremes */
    CHECK(chimera_phoneme_index_for_id(0) == -1);
    CHECK(chimera_phoneme_index_for_id(-7) == -1);
    CHECK(chimera_phoneme_index_for_id(-100) == -1);
    CHECK(chimera_phoneme_index_for_id(-110) == -1);
    CHECK(chimera_phoneme_index_for_id(100) == -1);
    CHECK(chimera_phoneme_index_for_id(158) == -1);
    CHECK(chimera_phoneme_index_for_id(210) == -1);
    CHECK(chimera_phoneme_index_for_id(300) == -1);
    CHECK(chimera_phoneme_index_for_id(312) == -1);
    CHECK(chimera_phoneme_index_for_id(326) == -1);
    CHECK(chimera_phoneme_index_for_id(328) == -1);
    CHECK(chimera_phoneme_index_for_id(INT32_MAX) == -1);
    CHECK(chimera_phoneme_index_for_id(INT32_MIN) == -1);
}

/* 1207 checks — every canonical catalog entry plays: all 99 forms start through
 * their exact catalog IPA, render finite bounded audio while open, carry valid
 * metadata (every engine category reachable through the catalog alone), stop
 * cleanly and leave a finite release tail; the two taps end intrinsically past
 * their span. One instance, 99 x 1653 + 2 x 8820 frames — bounded well under the
 * scenario budget (the per-manner audibility proofs live in `vowel`/`consonant`). */
static void scenario_play99(void)
{
    Chimera *c = chimera_create();
    ChimeraPhonemeInfo info;
    int seen[CHIMERA_PHONEME_GLOTTAL + 1] = {0};
    double hold_max = 0.0;
    uint32_t n, i;
    CHECK(c != NULL);
    n = chimera_phoneme_count();
    CHECK(n == 99);
    for (i = 0; i < n; i++) {
        const char *ipa = chimera_phoneme_ipa(i);
        CHECK(ipa != NULL);
        CHECK(chimera_start(c, ipa) == CHIMERA_OK);
        CHECK(chimera_is_started(c) == 1);
        CHECK(chimera_render(c, g_buf, 1102) == CHIMERA_OK);   /* 25 ms of hold */
        CHECK(buf_all_finite(g_buf, 1102));
        {
            const double m = buf_max_abs(g_buf, 1102);
            CHECK(m <= 1.05);
            if (m > hold_max)
                hold_max = m;
        }
        CHECK(chimera_phoneme_info(ipa, &info) == CHIMERA_OK);
        CHECK(info.category >= 0 && info.category <= CHIMERA_PHONEME_GLOTTAL);
        seen[info.category] = 1;
        chimera_stop(c);
        CHECK(chimera_is_started(c) == 0);
        CHECK(chimera_render(c, g_buf, 551) == CHIMERA_OK);    /* the release tail */
        CHECK(buf_all_finite(g_buf, 551));
        CHECK(buf_max_abs(g_buf, 551) <= 1.05);
    }
    CHECK(hold_max > 1e-3);   /* the holds were not all silent */
    /* the taps (canonical indices 81 "ɾ", 82 "ɽ") end intrinsically */
    CHECK(chimera_start(c, "\xc9\xbe") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 0);
    CHECK(chimera_start(c, "\xc9\xbd") == CHIMERA_OK);
    CHECK(chimera_render(c, g_buf, 8820) == CHIMERA_OK);
    CHECK(chimera_is_started(c) == 0);
    for (i = 0; i <= CHIMERA_PHONEME_GLOTTAL; i++)
        CHECK(seen[i] == 1);
    chimera_destroy(c);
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
    {"body_morph", 121, scenario_body_morph},
    {"hold", 27, scenario_hold},
    {"phoneme_transition", 115, scenario_phoneme_transition},
    {"phoneme_sequencing", 130, scenario_phoneme_sequencing},
    {"catalog", 124, scenario_catalog},
    {"phoneme_info", 243, scenario_phoneme_info},
    {"catalog99", 1489, scenario_catalog99},
    {"play99", 1207, scenario_play99},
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
