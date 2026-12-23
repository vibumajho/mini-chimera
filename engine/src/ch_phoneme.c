/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Phoneme-level code extracted from fm-1-chimera-vocal engine/ch_speech.c at commit
 * 482e18add3e94443bc18b3731ff6105518549543 (MIT; Jameson Hodge's CHIMERA, C port by
 * Shan-Sherif). Each section names the function it was extracted from. The planner-level
 * paths (Klatt durations, words, syllables, songs, intonation) are not imported; the
 * gesture atoms and the tables are, adapted to live hold semantics (see ch_phoneme.h).
 */
#include "ch_phoneme.h"
#include "ch_common.h"

#include <string.h>

/* --------------------------------------------------------------------- helpers --- */
/* (ch_speech.c's local helpers) */
static int is_nan(ch_real x) { return x != x; }
static int streq(const char *a, const char *b) { return strcmp(a, b) == 0; }
#define BIT(k) (1u << (k))
#define CH_NAN ((ch_real)__builtin_nanf(""))

/* ARPAbet -> IPA (ch_speech.c arpa()): the catalog API (ch_phoneme_arpa_*) reads this
 * same table, so a GUI's symbol list can never drift from what the resolver accepts */
static const char *const CH_ARPA[][2] = {
    {"AA", "ɑ"}, {"AE", "æ"}, {"AH", "ʌ"}, {"AO", "ɔ"}, {"AW", "aʊ"}, {"AY", "aɪ"}, {"EH", "ɛ"}, {"ER", "ɝ"},
    {"EY", "eɪ"}, {"IH", "ɪ"}, {"IY", "i"}, {"OW", "oʊ"}, {"OY", "ɔɪ"}, {"UH", "ʊ"}, {"UW", "u"}, {"B", "b"},
    {"CH", "tʃ"}, {"D", "d"}, {"DH", "ð"}, {"F", "f"}, {"G", "g"}, {"HH", "h"}, {"JH", "dʒ"}, {"K", "k"},
    {"L", "l"}, {"M", "m"}, {"N", "n"}, {"NG", "ŋ"}, {"P", "p"}, {"R", "ɹ"}, {"S", "s"}, {"SH", "ʃ"},
    {"T", "t"}, {"TH", "θ"}, {"V", "v"}, {"W", "w"}, {"Y", "j"}, {"Z", "z"}, {"ZH", "ʒ"}};
#define CH_ARPA_N ((uint32_t)(sizeof CH_ARPA / sizeof CH_ARPA[0]))

/* the catalog: every base ARPAbet symbol the resolver accepts, in the table's order */
uint32_t ch_phoneme_arpa_count(void)
{
    return CH_ARPA_N;
}

const char *ch_phoneme_arpa_symbol(uint32_t index)
{
    return index < CH_ARPA_N ? CH_ARPA[index][0] : 0;
}

static const char *arpa(const char *b, size_t n)
{
    unsigned i;
    for (i = 0; i < CH_ARPA_N; i++)
        if (strlen(CH_ARPA[i][0]) == n && !memcmp(CH_ARPA[i][0], b, n))
            return CH_ARPA[i][1];
    return 0;
}

/* diphthongs and r-coloured vowels expand to vowel sequences (ch_speech.c expand());
 * "ɚ" maps onto the single calibrated vowel "ɝ". One file-scope table: expand()
 * resolves through it, and the read-only accessors below expose the set's size and
 * each composite form's canonical IPA to the engine tests (WITHOUT a ch_phoneme.h
 * declaration, which is not this change's to edit): the canonical 99-entry catalog
 * (chimera.c) is validated against the actual calibrated tables plus this set, so a
 * supported form cannot be silently omitted. No allocation, no IO, no instance. */
static const char *const CH_EXPAND[][3] = {
    {"aɪ", "a", "ɪ"}, {"aʊ", "a", "ʊ"}, {"ɔɪ", "ɔ", "ɪ"}, {"eɪ", "e", "i"},
    {"oʊ", "o", "u"}, {"ɚ", "ɝ", 0},
};
#define CH_EXPAND_N ((uint32_t)(sizeof CH_EXPAND / sizeof CH_EXPAND[0]))

static int expand(const char *ipa, const char **a, const char **b)
{
    unsigned i;
    for (i = 0; i < CH_EXPAND_N; i++)
        if (streq(CH_EXPAND[i][0], ipa)) {
            *a = CH_EXPAND[i][1];
            *b = CH_EXPAND[i][2];
            return CH_EXPAND[i][2] ? 2 : 1;
        }
    return 0;
}

uint32_t ch_phoneme_expand_count(void)
{
    return CH_EXPAND_N;
}

const char *ch_phoneme_expand_ipa(uint32_t index)
{
    return index < CH_EXPAND_N ? CH_EXPAND[index][0] : 0;
}

/* --------------------------------------------------------------------- tables --- */
/* the whole-body tables (ch_speech.c's per-body pointers, made explicit instead of global) */
const ch_phon_tab_t *ch_phoneme_tab(int body)
{
    static const ch_phon_tab_t T[3] = {
        {CH_PHONEMES_MALE, CH_PHON_N, CH_VOWELS_MALE, CH_VOW_N},
        {CH_PHONEMES_FEMALE, CH_PHON_N, CH_VOWELS_FEMALE, CH_VOW_N},
        {CH_PHONEMES_CHILD, CH_PHON_N, CH_VOWELS_CHILD, CH_VOW_N},
    };
    if (body < 0 || body > 2)
        return &T[0];
    return &T[body];
}

/* ArticPatch::blend (ch_speech.c blend_x): each target the weighted mean of the bodies
 * that have one (a body without it leaves it to the others; none: none) */
static ch_real blend_x(const ch_real w[3], const ch_real *const x[3])
{
    ch_real sum = 0, wsum = 0;
    int b;
    for (b = 0; b < 3; b++)
        if (w[b] > 0 && !is_nan(x[b][0])) {
            sum += w[b] * x[b][0];
            wsum += w[b];
        }
    return wsum > 0 ? sum / wsum : CH_NAN;
}

int ch_phoneme_blend(const ch_real w[3], ch_phon_t *out_phon, ch_vowel_t *out_vow, ch_phon_tab_t *tab_out)
{
    int b, i, k, near_ = 0;
    if (!w || !out_phon || !out_vow || !tab_out)
        return -1;
    for (b = 0; b < 3; b++)
        if (w[b] > w[near_])
            near_ = b;
    for (i = 0; i < CH_PHON_N; i++) {           /* the nearest's inventory (the same in each), its targets blended */
        out_phon[i] = CH_PHONEMES_BODY[near_][i];
        for (k = 0; k < CH_NARTIC; k++) {
            const ch_real *x[3] = {&CH_PHONEMES_BODY[0][i].t[k], &CH_PHONEMES_BODY[1][i].t[k], &CH_PHONEMES_BODY[2][i].t[k]};
            out_phon[i].t[k] = blend_x(w, x);
        }
    }
    for (i = 0; i < CH_VOW_N; i++) {
        out_vow[i] = CH_VOWELS_BODY[near_][i];
        for (k = 0; k < CH_NARTIC; k++) {
            const ch_real *x[3] = {&CH_VOWELS_BODY[0][i].t[k], &CH_VOWELS_BODY[1][i].t[k], &CH_VOWELS_BODY[2][i].t[k]};
            out_vow[i].t[k] = blend_x(w, x);
        }
        {
            const ch_real *f1[3] = {&CH_VOWELS_BODY[0][i].f1, &CH_VOWELS_BODY[1][i].f1, &CH_VOWELS_BODY[2][i].f1};
            const ch_real *f2[3] = {&CH_VOWELS_BODY[0][i].f2, &CH_VOWELS_BODY[1][i].f2, &CH_VOWELS_BODY[2][i].f2};
            out_vow[i].f1 = blend_x(w, f1);
            out_vow[i].f2 = blend_x(w, f2);
        }
    }
    tab_out->phon = out_phon;
    tab_out->n_phon = CH_PHON_N;
    tab_out->vow = out_vow;
    tab_out->n_vow = CH_VOW_N;
    return 0;
}

/* ------------------------------------------------------------------ resolution --- */
/* the calibrated tables' entries (ch_speech.c phoneme() / vowel_artic()) */
static const ch_phon_t *phoneme_of(const ch_phon_tab_t *tab, const char *ipa)
{
    int i;
    for (i = tab->n_phon - 1; i >= 0; i--)
        if (streq(tab->phon[i].ipa, ipa))
            return &tab->phon[i];
    return 0;
}

static const ch_vowel_t *vowel_of(const ch_phon_tab_t *tab, const char *ipa)
{
    int i;
    for (i = 0; i < tab->n_vow; i++)
        if (streq(tab->vow[i].ipa, ipa))
            return &tab->vow[i];
    return 0;
}

int ch_phoneme_resolve(const ch_phon_tab_t *tab, const char *sym, ch_phoneme_ref_t *out)
{
    char work[16];
    size_t n;
    int stress = -1, i;
    const char *ipa, *a, *b;
    const ch_vowel_t *v;
    if (out)
        out->valid = 0;
    if (!tab || !tab->phon || !tab->vow || !sym || !out)
        return 0;
    n = strlen(sym);
    if (n == 0 || n >= sizeof work)
        return 0;
    memcpy(work, sym, n);
    work[n] = 0;
    /* an ARPAbet stress digit (only on ARPAbet-shaped names) */
    if (n >= 2 && work[n - 1] >= '0' && work[n - 1] <= '2') {
        stress = work[n - 1] - '0';
        work[n - 1] = 0;
    }
    /* ARPAbet first ("AH0" -> schwa, "ER0" -> r-coloured schwa, ch_arpabet()'s rules) */
    ipa = arpa(work, strlen(work));
    if (ipa) {
        if (stress == 0 && streq(ipa, "ʌ"))
            ipa = "ə";
        if (stress == 0 && streq(ipa, "ɝ"))
            ipa = "ɚ";
    } else if (stress >= 0) {
        return 0;   /* a digit on something that is not ARPAbet */
    } else {
        ipa = work;
    }
    /* a vowel, a diphthong, or a consonant */
    if ((v = vowel_of(tab, ipa)) != 0) {
        out->valid = 1;
        out->is_vowel = 1;
        out->def = 0;
        out->vow = v;
        out->vow2 = 0;
        return 1;
    }
    if ((i = expand(ipa, &a, &b)) != 0) {
        const ch_vowel_t *v1 = vowel_of(tab, a);
        if (!v1)
            return 0;
        out->valid = 1;
        out->is_vowel = 1;
        out->def = 0;
        out->vow = v1;
        out->vow2 = i == 2 ? vowel_of(tab, b) : 0;
        return 1;
    }
    {
        const ch_phon_t *d = phoneme_of(tab, ipa);
        if (!d)
            return 0;
        out->valid = 1;
        out->is_vowel = 0;
        out->def = d;
        out->vow = 0;
        out->vow2 = 0;
        return 1;
    }
}

/* ------------------------------------------------------------- gesture atoms --- */
/* live-hold constants (fm-1 sing.rs's live path: LIVE_T0, HOLD; the hold span and its
 * extension margin live in ch_phoneme.h, shared with the tests) */
#define CH_LIVE_T0 R(-0.045)     /* gestures open just before `now`, as the live path has them */
#define CH_EXTEND_EPS R(0.05)    /* a gesture ending this near the hold end sustains it */
#define CH_TRILL_MARGIN R(0.4)   /* keep trill bursts scheduled this far ahead */
#define CH_TRILL_HZ R(26.0)      /* the driven trill's rate (ch_speech.c CH_M_TRILL) */
#define CH_TRILL_CLOSE R(0.35)   /* the closure share of a trill cycle */
#define CH_DIP_T R(0.13)         /* PORT: a diphthong's fixed internal transition (s), then hold */
#define CH_VOT R(0.02)           /* aspirated release VOT (s), as the planner's DEFAULT_VOT path */
#define CH_VOT_SHORT R(0.005)    /* a voiced stop's short release puff */

/* one gesture into the score (ch_speech.c gesture()/one(), made instance-safe: built on
 * the stack and handed to ch_score_add, which counts the ones that do not fit) */
static void gesture_add(ch_control_t *c, ch_real t0, ch_real t1, ch_real ri, ch_real ro, ch_real strength,
                        ch_real speed, const ch_real targets[CH_NCONTROL], uint32_t tag)
{
    ch_gesture_t g;
    int k;
    g.t0 = t0;
    g.t1 = t1;
    g.ramp_in = ri;
    g.ramp_out = ro;
    g.strength = strength;
    g.speed = speed;
    g.release_hold = CH_NAN;
    g.tag = (ch_real)tag;
    for (k = 0; k < CH_NCONTROL; k++)
        g.targets[k] = targets ? targets[k] : CH_NAN;
    ch_score_add(&c->score, &g);
}

static void one(ch_control_t *c, ch_real t0, ch_real t1, ch_real ri, ch_real ro, ch_real strength, int key,
                ch_real x, uint32_t tag)
{
    ch_real t[CH_NCONTROL];
    int k;
    for (k = 0; k < CH_NCONTROL; k++)
        t[k] = CH_NAN;
    t[key] = x;
    gesture_add(c, t0, t1, ri, ro, strength, CH_NAN, t, tag);
}

/* a consonant constriction held acoustically from a to b (ch_speech.c oral_gestures()):
 * a dominant gesture on its own articulators, a weak one on the rest; movement latencies
 * compensated so the acoustic closure and release land on a and b */
static void oral_gestures(ch_control_t *c, const ch_phon_t *def, const ch_real *tg, ch_real a, ch_real b,
                          ch_real speed, uint32_t tag)
{
    ch_real dom[CH_NARTIC], sec[CH_NARTIC], sp, lead, early, place = CH_NAN;
    int k, has_dom = 0, has_sec = 0, body_only = 1, lips_only = 1, closing, alveolar;
    for (k = 0; k < CH_NARTIC; k++) {
        dom[k] = sec[k] = CH_NAN;
        if (is_nan(tg[k]))
            continue;
        if (def->dominant & BIT(k)) {
            dom[k] = tg[k];
            has_dom = 1;
        } else {
            sec[k] = tg[k];
            has_sec = 1;
        }
    }
    for (k = 0; k < CH_NARTIC; k++) {
        if (!(def->dominant & BIT(k)))
            continue;
        if (k != CH_TB_X && k != CH_TB_Y && k != CH_ROOT)
            body_only = 0;
        if (k != CH_LIP_AP && k != CH_LABIODENTAL)
            lips_only = 0;
    }
    /* the dorsum is heavy: its releases are slower than tip and lip releases */
    sp = body_only ? R(1.0) + (speed - R(1.0)) * R(0.35) : speed;
    closing = def->manner == CH_M_STOP || def->manner == CH_M_NASAL || def->manner == CH_M_AFFRICATE;
    lead = closing ? (body_only ? R(0.034) : lips_only ? R(0.019) : R(0.02)) : 0;
    early = closing ? (body_only ? R(0.024) : lips_only ? R(0.022) : R(0.031)) : R(0.008);
    if (has_dom) {
        ch_real t[CH_NCONTROL];
        int q;
        for (q = 0; q < CH_NCONTROL; q++)
            t[q] = CH_NAN;
        for (k = 0; k < CH_NARTIC; k++)
            t[k] = dom[k];
        gesture_add(c, a - early, mx(a + R(0.01), b - lead), R(0.03), body_only ? R(0.03) : R(0.018), R(40.0), sp, t, tag);
        /* (release_hold stays unset: the live stop's release belongs to chimera_stop) */
    }
    /* alveolars front the tongue body during the closure (the alveolar F2 locus) */
    alveolar = streq(def->place, "alveolar") && is_nan(tg[CH_TB_X])
               && (def->manner == CH_M_STOP || def->manner == CH_M_NASAL || def->manner == CH_M_FRICATIVE
                   || def->manner == CH_M_AFFRICATE || def->manner == CH_M_TAP);
    if (alveolar) {
        ch_real t[CH_NCONTROL];
        int q;
        for (q = 0; q < CH_NCONTROL; q++)
            t[q] = CH_NAN;
        t[CH_TB_X] = R(3.2);
        t[CH_TB_Y] = R(7.4);
        gesture_add(c, a, b, R(0.05), R(0.05), R(1.2), CH_NAN, t, tag);
    }
    if (has_sec) {
        /* a velar's front-back place follows the vowel: its own tbX only weakly */
        if (body_only && !is_nan(sec[CH_TB_X])) {
            place = sec[CH_TB_X];
            sec[CH_TB_X] = CH_NAN;
            has_sec = 0;
            for (k = 0; k < CH_NARTIC; k++)
                if (!is_nan(sec[k]))
                    has_sec = 1;
        }
        if (has_sec) {
            ch_real t[CH_NCONTROL];
            int q;
            for (q = 0; q < CH_NCONTROL; q++)
                t[q] = CH_NAN;
            for (k = 0; k < CH_NARTIC; k++)
                t[k] = sec[k];
            gesture_add(c, a, b, R(0.05), R(0.05), R(2.2), CH_NAN, t, tag);
        }
        if (!is_nan(place))
            one(c, a, b, R(0.05), R(0.05), R(0.25), CH_TB_X, place, tag);
    }
}

/* the phonation gestures over [a, b] (ch_speech.c plan_utterance()'s phonation block,
 * laid out over the hold; the release behaviour is ch_phoneme_stop's) */
static void phonation_gestures(ch_control_t *c, const ch_phon_t *d, ch_real a, ch_real b, uint32_t tag)
{
    if (d->glottal == CH_G_OPEN) {
        one(c, a - R(0.01), b, R(0.03), R(0.035), R(5.0), CH_ABDUCTION, R(0.33), tag);
    } else if (d->glottal == CH_G_BREATHY) {
        one(c, a, b, R(0.03), R(0.03), R(5.0), CH_ABDUCTION, R(0.1), tag);
    } else if (d->glottal == CH_G_STOP) {
        one(c, a, b, R(0.012), R(0.015), R(8.0), CH_CLOSURE, R(1.0), tag);
    } else if (!d->voiced) {
        if (d->manner == CH_M_STOP || d->manner == CH_M_AFFRICATE) {
            /* PORT: held voiceless stop/affricate — the folds stay slightly open through
             * the closure; the aspiration burst lands on stop */
            one(c, a, b, R(0.035), R(0.01), R(6.0), CH_ABDUCTION, R(0.22), tag);
        } else {
            one(c, a - R(0.015), b, R(0.03), R(0.03), R(6.0), CH_ABDUCTION, R(0.3), tag);
        }
    } else if (d->manner == CH_M_FRICATIVE) {
        one(c, a, b, R(0.03), R(0.03), R(3.0), CH_ABDUCTION, R(0.035), tag);
    }
}

/* a consonant's gestures over [a, b] (the planner's manner switch, minus the spoken-only
 * pre-placed-behind-closure path and the score-driven trill) */
static void consonant_gestures(ch_control_t *c, const ch_phon_t *d, ch_real a, ch_real b, uint32_t tag)
{
    switch (d->manner) {
    case CH_M_STOP:
    case CH_M_NASAL:
        oral_gestures(c, d, d->t, a, b, R(1.55), tag);
        break;
    case CH_M_TAP:
        oral_gestures(c, d, d->t, a, b, R(2.8), tag);
        break;
    case CH_M_AFFRICATE:
        oral_gestures(c, d, d->t, a, b, R(2.0), tag);
        break;
    case CH_M_TRILL:
        /* driven trill: rapid alternation of near-closure and release (ch_speech.c); the
         * bursts are scheduled incrementally in ch_phoneme_tick */
        break;
    case CH_M_FRICATIVE:
    case CH_M_APPROXIMANT:
    case CH_M_LATERAL:
    default:
        oral_gestures(c, d, d->t, a, b, R(1.3), tag);
        break;
    }
    /* nasality: the velum lowers in anticipation and seals again by the end */
    if (d->nasal)
        one(c, a - R(0.02), b - R(0.02), R(0.05), R(0.03), R(4.0), CH_VELUM, R(0.45), tag);
    phonation_gestures(c, d, a, b, tag);
}

/* the breath gesture (the planner's utterance-wide breath, one per hold) */
static void breath_gesture(ch_control_t *c, ch_real a, ch_real b, uint32_t tag)
{
    one(c, a, b, R(0.04), R(0.07), R(1.0), CH_BREATH, R(1.0), tag);
}

/* one vowel gesture: the row's CH_NARTIC articulator targets, the source keys left unset
 * (the planner copies only CH_NARTIC — never read past the vowel row) */
static void vowel_gesture_add(ch_control_t *c, const ch_vowel_t *v, ch_real t0, ch_real t1, ch_real ri, ch_real ro,
                              uint32_t tag)
{
    ch_real t[CH_NCONTROL];
    int k;
    for (k = 0; k < CH_NCONTROL; k++)
        t[k] = CH_NAN;
    for (k = 0; k < CH_NARTIC; k++)
        t[k] = v->t[k];
    gesture_add(c, t0, t1, ri, ro, R(1.0), CH_NAN, t, tag);
}

/* the vowel gestures laid out at start (the planner's vowel gestures, the diphthong
 * split at a fixed internal transition: PORT, live hold — the spoken split shares a
 * Klatt duration this engine does not schedule; the first component is finite, the
 * second sustains to the hold end) */
static void vowel_gestures(ch_control_t *c, const ch_phoneme_state_t *st, ch_real a, ch_real hold_end, uint32_t tag)
{
    ch_real t0 = a + R(0.015);   /* the live path's small lead (sing.rs t0 LIVE_T0 + 0.06) */
    if (st->dip) {
        vowel_gesture_add(c, st->vow, t0, t0 + CH_DIP_T + R(0.03), R(0.04), R(0.03), tag);
        vowel_gesture_add(c, st->vow2, t0 + CH_DIP_T, hold_end, R(0.05), R(0.07), tag);
    } else {
        vowel_gesture_add(c, st->vow, t0, hold_end, R(0.04), R(0.07), tag);
    }
}

/* ------------------------------------------------------------------- the state --- */

void ch_phoneme_init(ch_phoneme_state_t *st)
{
    memset(st, 0, sizeof *st);
}

int ch_phoneme_started(const ch_phoneme_state_t *st, ch_real now)
{
    if (!st || !st->active)
        return 0;
    if (!st->sustainable && now >= st->tap_end)
        return 0;
    return 1;
}

/* the release behaviour (the planner's stop/affricate phonation, moved to the release
 * instant: PORT, live hold — the spoken path folds it into a segment duration). `now`
 * is the release clock; the gestures carry the phoneme state's current (outgoing)
 * tag. `aspirated` only ever selects a voiceless stop's burst: 1 the full aspiration
 * (chimera_stop), 0 the short unaspirated puff (a live handover — upstream
 * ch_speech.c gives consonant boundaries this weak burst whenever the next segment is
 * not a vowel; only a vowel boundary out of a stop that was not itself immediately
 * preceded by "s" keeps the full one).
 * Voiced stops always take the short path and an affricate its fricative release, as
 * before. */
static void release_behaviour(ch_phoneme_state_t *st, ch_control_t *c, ch_real now, int aspirated)
{
    const ch_phon_t *d = st->def;
    const ch_phon_tab_t *tab = st->tab;
    if (!d || !tab)
        return;   /* vowels just release */
    if (d->glottal == CH_G_STOP)
        return;   /* the glottal stop releases through its own ramp */
    if (d->manner == CH_M_STOP) {
        if (d->voiced || !aspirated)
            one(c, now, now + CH_VOT_SHORT, R(0.02), R(0.02), R(6.0), CH_ABDUCTION, R(0.22), st->tag);
        else
            one(c, now, now + CH_VOT, R(0.035), R(0.045), R(6.0), CH_ABDUCTION, R(0.36), st->tag);
    } else if (d->manner == CH_M_AFFRICATE) {
        const ch_phon_t *rel = d->release ? phoneme_of(tab, d->release) : 0;
        if (rel)
            oral_gestures(c, rel, rel->t, now + R(0.008), now + R(0.07), R(1.4), st->tag);
        if (!d->voiced)
            one(c, now + R(0.008), now + R(0.07), R(0.03), R(0.03), R(6.0), CH_ABDUCTION, R(0.3), st->tag);
    }
}

/* install a resolved symbol as the live phoneme under a fresh tag (the layout
 * ch_phoneme_start and ch_phoneme_transition share): rows into st, the gestures over
 * the hold from `now`, the breath with them. The caller resolved `ref` already and
 * has established st->previous_was_s (install leaves the history alone: a start
 * clears it, a live transition derives it from the outgoing phoneme). */
static int phoneme_install(ch_phoneme_state_t *st, ch_control_t *c, const ch_phon_tab_t *tab,
                           const ch_phoneme_ref_t *ref, ch_real now)
{
    st->next_tag++;
    st->tag = st->next_tag;
    st->tab = tab;
    st->def = ref->def;
    st->vow = ref->vow;
    st->vow2 = ref->vow2;
    st->is_vowel = ref->is_vowel;
    st->dip = ref->vow2 != 0;
    st->sustainable = 1;
    st->trill = 0;
    st->hold_end = now + CH_PHON_HOLD;
    st->active = 1;
    if (ref->is_vowel) {
        st->manner = CH_M_VOWEL;
        vowel_gestures(c, st, now, st->hold_end, st->tag);
    } else {
        const ch_phon_t *d = ref->def;
        st->manner = d->manner;
        st->voiced = d->voiced;
        st->nasal = d->nasal;
        st->glottal = d->glottal;
        if (d->manner == CH_M_TRILL) {
            /* bursts come from ch_phoneme_tick, a few ahead of the clock */
            st->trill = 1;
            st->trill_next = now + R(0.01);
        } else if (d->manner == CH_M_TAP) {
            /* intrinsically short: gestures over its table duration, then done */
            st->sustainable = 0;
            st->tap_end = now + d->dur + R(0.09);   /* + the ramps' tail */
            consonant_gestures(c, d, now, now + d->dur, st->tag);
        } else {
            consonant_gestures(c, d, now, st->hold_end, st->tag);
        }
    }
    breath_gesture(c, now + CH_LIVE_T0, st->hold_end, st->tag);
    return 0;
}

int ch_phoneme_start(ch_phoneme_state_t *st, ch_control_t *c, const ch_phon_tab_t *tab, const char *sym, ch_real now)
{
    ch_phoneme_ref_t ref;
    if (!st || !c || !tab || !sym)
        return -1;
    if (!ch_phoneme_resolve(tab, sym, &ref) || !ref.valid)
        return -1;
    if (st->active)
        ch_phoneme_stop(st, c, now);   /* the previous phoneme closes with its release */
    st->previous_was_s = 0;   /* a fresh start is a lifecycle break: no history */
    return phoneme_install(st, c, tab, &ref, now);
}

int ch_phoneme_transition(ch_phoneme_state_t *st, ch_control_t *c, const ch_phon_tab_t *tab,
                          const char *sym, ch_real now)
{
    ch_phoneme_ref_t ref;
    if (!st || !c || !tab || !sym)
        return -1;
    if (!ch_phoneme_resolve(tab, sym, &ref) || !ref.valid)
        return -1;
    if (!st->active) {
        st->previous_was_s = 0;   /* nothing open: exactly a start, no history */
        return phoneme_install(st, c, tab, &ref, now);
    }
    if (!ch_phoneme_started(st, now)) {
        /* a finished tap still marked active hands over anyway, but this is a
         * lifecycle break, not continuous play: no release behaviour, history cleared */
        st->previous_was_s = 0;
        ch_score_release(&c->score, (ch_real)st->tag, now);
        return phoneme_install(st, c, tab, &ref, now);
    }
    /* the co-articulated handover: the open tag's gestures ramp out at `now`
     * (ch_score_release) and the voice gate is not touched — the new phoneme's
     * gestures, its breath included, take over under a fresh tag while the audio
     * state (pressures, glottis, gate, pitch, articulators) continues. The outgoing
     * stop/affricate always releases at `now` under the OLD tag (it still owns the
     * closure), before phoneme_install replaces the state — into an open-airflow
     * phoneme or into another closure alike (an upstream adaptation: FM-1's live path
     * gives consonant boundaries the weak burst and the planner always schedules an
     * affricate's release). A voiceless stop aspirates fully only into a vowel — and
     * not when the stop itself was immediately preceded by "s" (the history stored
     * from the OUTGOING phoneme's own predecessor, s→k→vowel); every other stop
     * boundary takes the short unaspirated path. */
    ch_score_release(&c->score, (ch_real)st->tag, now);
    release_behaviour(st, c, now, ref.is_vowel && !st->previous_was_s);
    st->previous_was_s = !st->is_vowel && st->def && streq(st->def->ipa, "s");
    return phoneme_install(st, c, tab, &ref, now);
}

void ch_phoneme_stop(ch_phoneme_state_t *st, ch_control_t *c, ch_real now)
{
    if (!st || !c || !st->active)
        return;
    ch_score_release(&c->score, (ch_real)st->tag, now);
    release_behaviour(st, c, now, 1);   /* a note-off keeps the full aspiration */
    st->active = 0;
    st->trill = 0;
    st->previous_was_s = 0;   /* a stop ends the continuous-play chain */
}

void ch_phoneme_tick(ch_phoneme_state_t *st, ch_control_t *c, ch_real now)
{
    if (!st || !c || !st->active)
        return;
    /* an expired tap (marked active only so a later transition can still hand over):
     * its continuous-play history ends here, at the expiry the sounding chain broke —
     * the dead-tap handover's own clear stays as a backstop */
    if (!st->sustainable && now >= st->tap_end)
        st->previous_was_s = 0;
    /* extend the hold in place long before the nominal span runs out (taps: no hold to
     * extend): every same-tag gesture that reaches the current hold end within the
     * release-lead epsilon slides by the extension, keeping its own offset — the oral
     * dominant gestures end hold_end - lead again, the nasal's velum hold_end - 0.02,
     * the phonation and breath gestures the hold end itself. The diphthong's short
     * first component and the trill's finite bursts (their ends are far inside the
     * hold) stay exactly as they are. No gesture is added, dropped or rebuilt. */
    if (st->sustainable && now > st->hold_end - CH_REARM_MARGIN) {
        ch_score_t *s = &c->score;
        ch_real new_end = now + CH_PHON_HOLD, delta = new_end - st->hold_end;
        int i;
        for (i = 0; i < s->n; i++) {
            ch_gesture_t *g = &s->g[i];
            if (g->tag == (ch_real)st->tag && g->t1 >= st->hold_end - CH_EXTEND_EPS)
                g->t1 += delta;
        }
        st->hold_end = new_end;
    }
    /* the trill's cycles, a few ahead of the clock: the closure half from the phoneme's
     * oral gestures, then the release half actively driving the closure articulators
     * back to the neutral posture (CHIMERA's "near-closure and release" alternation — a
     * spoken trill's inertia covered the open half over its ~3 cycles; a held one needs
     * it spelled out, or the tongue pins at the closure and the sound muffles) */
    if (st->trill)
        while (st->trill_next < now + CH_TRILL_MARGIN) {
            ch_real open_t[CH_NCONTROL], cycle = R(1.0) / CH_TRILL_HZ, close = CH_TRILL_CLOSE / CH_TRILL_HZ;
            int k, q;
            oral_gestures(c, st->def, st->def->t, st->trill_next, st->trill_next + close, R(3.2), st->tag);
            for (q = 0; q < CH_NCONTROL; q++)
                open_t[q] = CH_NAN;
            for (k = 0; k < CH_NARTIC; k++)
                if (st->def->dominant & BIT(k))
                    open_t[k] = CH_NEUTRAL[k];
            gesture_add(c, st->trill_next + close, st->trill_next + cycle, R(0.008), R(0.008), R(40.0), R(3.2),
                        open_t, st->tag);
            st->trill_next += cycle;
        }
}

/* ------------------------------------------------------------- body morph --- */

/* ch_phoneme_retarget's score half (an open phoneme only): the same-tag gestures'
 * articulator targets become the new rows' values; everything else about each gesture
 * (t0/t1, ramps, strength, speed, tag) is untouched */
static void retarget_score(const ch_phoneme_state_t *st, ch_control_t *c)
{
    ch_score_t *s = &c->score;
    int i, k;
    for (i = 0; i < s->n; i++) {
        ch_gesture_t *g = &s->g[i];
        int n_keys = 0, src_key = 0;
        if ((uint32_t)g->tag != st->tag)
            continue;
        for (k = 0; k < CH_NCONTROL; k++)
            if (!is_nan(g->targets[k])) {
                n_keys++;
                if (k >= CH_NARTIC)
                    src_key = 1;
            }
        /* the breath and every other source control (abduction, closure, f0, vibrato)
         * keep their meaning */
        if (n_keys == 0 || src_key)
            continue;
        if (st->is_vowel) {
            /* the vowel rows: a diphthong's finite first part vs the sustaining one */
            const ch_vowel_t *v = st->dip && g->t1 < st->hold_end - CH_EXTEND_EPS ? st->vow
                                  : st->vow2 ? st->vow2 : st->vow;
            if (v)
                for (k = 0; k < CH_NARTIC; k++)
                    g->targets[k] = v->t[k];
            continue;
        }
        if (!st->def)
            continue;
        /* the alveolars' fronted tongue-body pair (oral_gestures' place constant, laid
         * where the row has no TB target) is a place, not the row's values: keep */
        if (!is_nan(g->targets[CH_TB_X]) && !is_nan(g->targets[CH_TB_Y])
            && g->targets[CH_TB_X] == R(3.2) && g->targets[CH_TB_Y] == R(7.4)
            && is_nan(st->def->t[CH_TB_X]))
            continue;
        /* the trill's open half drives the closure articulators to the neutral posture
         * (template coordinates, the same in every body): keep */
        {
            int dom_match = 1, neutral = 1;
            for (k = 0; k < CH_NARTIC; k++) {
                if (is_nan(g->targets[k])) {
                    if (st->def->dominant & BIT(k))
                        dom_match = 0;
                } else {
                    if (!(st->def->dominant & BIT(k)))
                        dom_match = 0;
                    if (g->targets[k] != CH_NEUTRAL[k])
                        neutral = 0;
                }
            }
            if (dom_match && neutral)
                continue;
        }
        /* the nasal's velum lowering is a posture (template coordinates), not the
         * row's: keep */
        if (n_keys == 1 && !is_nan(g->targets[CH_VELUM]) && g->targets[CH_VELUM] == R(0.45))
            continue;
        /* the row's values at the keys the gesture carries (a new NaN removes the
         * stale target; the layout-time dominant/secondary split is preserved) */
        for (k = 0; k < CH_NARTIC; k++)
            if (!is_nan(g->targets[k]))
                g->targets[k] = st->def->t[k];
    }
}

int ch_phoneme_retarget(ch_phoneme_state_t *st, ch_control_t *c, const ch_phon_tab_t *tab)
{
    const ch_phon_t *def = 0;
    const ch_vowel_t *vow = 0, *vow2 = 0;
    if (!st || !c || !tab)
        return -1;
    /* resolve every new row first: all-or-nothing */
    if (st->def && !(def = phoneme_of(tab, st->def->ipa)))
        return -1;
    if (st->vow && !(vow = vowel_of(tab, st->vow->ipa)))
        return -1;
    if (st->vow2 && !(vow2 = vowel_of(tab, st->vow2->ipa)))
        return -1;
    st->tab = tab;
    st->def = def;
    st->vow = vow;
    st->vow2 = vow2;
    if (st->active)
        retarget_score(st, c);   /* a release tail keeps its in-flight gestures */
    return 0;
}
