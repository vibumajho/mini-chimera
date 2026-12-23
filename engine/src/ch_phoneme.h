/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Phoneme-level layer extracted from fm-1-chimera-vocal's engine/ch_speech.c (MIT; see
 * engine/NOTICE.md): the calibrated per-body phoneme/vowel tables and their blending,
 * single-symbol ARPAbet/IPA resolution, diphthong expansion, and the gesture atoms the
 * planner builds (oral constriction, phonation, breath).
 *
 * PORT SCOPE: ch_speech.c's text/G2P, CMUdict, Klatt durations, word/syllable/utterance
 * and song planning are intentionally NOT imported (no words, songs or scheduling in
 * this engine). What remains is adapted to live hold semantics: chimera's callers open a
 * phoneme (ch_phoneme_start) and close it (ch_phoneme_stop):
 *   - vowels and sustainable consonants hold until stop (a nominal CH_PHON_HOLD spans the
 *     gestures; stop releases them, and ch_phoneme_tick extends the hold's sustaining
 *     gestures in place long before a 30 s hold could ever run out);
 *   - stop/affricate release behaviour is added on stop (aspiration / fricative release),
 *     never scaled by a held duration — and at every live transition, where the
 *     outgoing stop/affricate releases under its own tag at the handover (see
 *     ch_phoneme_transition);
 *   - taps end intrinsically (their table duration);
 *   - trills are scheduled incrementally, a few bursts ahead of the clock, so a long
 *     hold cannot overflow the gestural score.
 *
 * The mutable table pointers and the static spare gesture of ch_speech.c are gone: the
 * tables are passed explicitly (a blend lives in the caller's own storage) and every
 * gesture is built on the stack, so instances are independent. */
#ifndef CH_PHONEME_H
#define CH_PHONEME_H

#include "ch_control.h"

/* live-hold constants (shared with the tests; ch_common.h's R() is not a header macro) */
#define CH_PHON_HOLD ((ch_real)30.0)   /* a held phoneme's nominal span (s); stop releases,
                                        * ch_phoneme_tick extends the gestures in place */
#define CH_REARM_MARGIN ((ch_real)5.0) /* extend this long before the span would run out */

/* the calibrated rows' types and enums (ch_speech.c's table definitions, which the
 * generated ch_phon_data.h rows are written against; extracted verbatim) */
enum { CH_M_VOWEL, CH_M_STOP, CH_M_NASAL, CH_M_FRICATIVE, CH_M_AFFRICATE, CH_M_APPROXIMANT, CH_M_LATERAL, CH_M_TAP,
       CH_M_TRILL, CH_M_GLOTTAL };
enum { CH_G_NONE, CH_G_OPEN, CH_G_BREATHY, CH_G_STOP };
typedef struct {
    const char *ipa;
    uint8_t manner, voiced, nasal, glottal;
    const char *place;
    ch_real dur;                 /* the spoken duration (the tap's intrinsic length) */
    const char *release;         /* an affricate's release fricative (IPA) */
    uint32_t dominant;           /* ArticKey bits */
    ch_real t[CH_NARTIC];        /* NaN: none */
} ch_phon_t;
typedef struct {
    const char *ipa;
    ch_real t[CH_NARTIC];
    ch_real f1, f2;              /* its calibrated formants (Hz) */
} ch_vowel_t;

#include "ch_phon_data.h"

/* the tables' sizes (the same inventory in each body, so the male's is the size) */
#define CH_PHON_N ((int)(sizeof(CH_PHONEMES_MALE) / sizeof(CH_PHONEMES_MALE[0])))
#define CH_VOW_N ((int)(sizeof(CH_VOWELS_MALE) / sizeof(CH_VOWELS_MALE[0])))

/* one body's (or one blend's) calibrated tables */
typedef struct {
    const ch_phon_t *phon;      /* CH_PHON_N consonant definitions */
    int n_phon;
    const ch_vowel_t *vow;      /* CH_VOW_N vowels */
    int n_vow;
} ch_phon_tab_t;

/* the whole-body tables, body 0 male, 1 female, 2 child (voice_bodies.h's CH_BODIES order) */
const ch_phon_tab_t *ch_phoneme_tab(int body);

/* Blend the three bodies' tables into caller storage (ch_speech.c's ch_speech_blend /
 * ArticPatch::blend: each target the weighted mean of the bodies that have one; a body
 * without a target leaves it to the others). w[] are the male/female/child weights (they
 * should sum to 1). out_phon/out_vow must hold CH_PHON_N / CH_VOW_N entries; tab_out is
 * filled to read them. Returns 0, or -1 on a NULL/invalid request. */
int ch_phoneme_blend(const ch_real w[3], ch_phon_t *out_phon, ch_vowel_t *out_vow,
                     ch_phon_tab_t *tab_out);

/* one resolved symbol */
typedef struct {
    int valid;
    int is_vowel;
    const ch_phon_t *def;    /* consonant definition (vowels: NULL) */
    const ch_vowel_t *vow;   /* vowel (diphthongs: the first target) */
    const ch_vowel_t *vow2;  /* diphthong's second target (otherwise NULL) */
} ch_phoneme_ref_t;

/* Resolve a single ARPAbet phone (with optional stress digit, "AH0") or IPA symbol
 * ("ɑ", "aɪ", "tʃ") against a table set. 1 and filled on success, 0 unknown. */
int ch_phoneme_resolve(const ch_phon_tab_t *tab, const char *sym, ch_phoneme_ref_t *out);

/* the catalog: every base ARPAbet symbol the resolver accepts (the arpa table's stable
 * order; out-of-range: NULL) — the public chimera_arpabet_* API reads these */
uint32_t ch_phoneme_arpa_count(void);
const char *ch_phoneme_arpa_symbol(uint32_t index);

/* one engine instance's live phoneme (no statics: instances are independent) */
typedef struct {
    int active;              /* a phoneme is open (held, or a tap still sounding) */
    uint32_t next_tag;       /* gesture tags, 1.. */
    uint32_t tag;            /* the open phoneme's tag */
    ch_real hold_end;        /* score clock the current gestures were laid out to */
    ch_real tap_end;         /* taps: when they are done */
    int sustainable;         /* 1: holds until stop; 0: a tap */
    int is_vowel, dip, trill;
    int manner, voiced, nasal, glottal;
    int previous_was_s;      /* one-bit continuous-play history: 1 when the phoneme
                              * immediately before the current one — in an unbroken
                              * chain of live transitions — was IPA "s" (it de-aspirates
                              * the outgoing stop's handover release: the full
                              * aspiration survives only into a vowel, and only when
                              * this history is clear). Exists only within continuous
                              * play: cleared at every lifecycle break (ch_phoneme_start,
                              * a tap's expiry in ch_phoneme_tick, a dead-tap handover,
                              * ch_phoneme_stop) and by ch_phoneme_init's memset reset;
                              * ch_phoneme_retarget (a body morph) leaves it alone so
                              * a continuous morph keeps the context. */
    ch_real trill_next;      /* the next trill burst's start */
    const ch_phon_tab_t *tab;/* the tables it started from (the engine's current body mix) */
    const ch_phon_t *def;    /* borrowed from the tables (they outlive the state) */
    const ch_vowel_t *vow, *vow2;
} ch_phoneme_state_t;

void ch_phoneme_init(ch_phoneme_state_t *st);
/* Open `sym` at score clock `now`: gestures into c's score, tagged so a later stop
 * releases exactly them. A fresh start clears the continuous-play history (any open
 * phoneme first closes with its full release behaviour, as ch_phoneme_stop does).
 * 0, or -1 unknown symbol (state untouched). */
int ch_phoneme_start(ch_phoneme_state_t *st, ch_control_t *c, const ch_phon_tab_t *tab,
                     const char *sym, ch_real now);
/* Hand the sounding phoneme over to `sym` at score clock `now` (chimera_transition):
 * the open tag's gestures release at `now` — ch_score_release, as ch_phoneme_stop
 * does — and the OUTGOING stop/affricate's release behaviour plays at `now` under the
 * OLD tag before the install, at every live handover (into an open-airflow phoneme or
 * into another closure alike; an upstream adaptation — the weak consonant-boundary
 * burst of FM-1's live path and the planner's always-scheduled affricate release): a
 * voiceless stop aspirates fully only when `sym` is a vowel and the previous-was-s
 * history is clear (see previous_was_s in ch_phoneme_state_t: the history is the
 * OUTGOING phoneme's own predecessor, so s→k→vowel de-aspirates the k), otherwise it
 * takes the
 * short unaspirated release; a voiced stop uses its short release and an affricate
 * its fricative release, exactly as on stop. The voice gate is never touched. Then a
 * fresh tag installs `sym`'s rows, gestures and hold_end exactly as ch_phoneme_start
 * would, so the new phoneme's own stop/release and hold behaviour follow; the history
 * is re-derived from the outgoing phoneme. The audio state (pressures, glottis phase,
 * gate, pitch glide, articulator x/v) is not touched. With nothing open it is exactly
 * ch_phoneme_start (history cleared); a finished tap still marked active hands over
 * the same way, with no release behaviour and the history cleared — a lifecycle
 * break, not continuous play. 0, or -1 unknown symbol (state untouched). */
int ch_phoneme_transition(ch_phoneme_state_t *st, ch_control_t *c, const ch_phon_tab_t *tab,
                          const char *sym, ch_real now);
/* Close it: release the tag's gestures at `now` and add the release behaviour (the
 * full aspiration for a voiceless stop). Clears the continuous-play history. */
void ch_phoneme_stop(ch_phoneme_state_t *st, ch_control_t *c, ch_real now);
/* 1 while it sounds (held, or within a tap's span). */
int ch_phoneme_started(const ch_phoneme_state_t *st, ch_real now);
/* Once per control step, before ch_control_step: extend the open hold's sustaining
 * gestures in place (same tag) to the new hold end long before it would run out — the
 * diphthong's short first component and the trill's finite bursts are left alone —
 * keep the trill's bursts scheduled a little ahead of the clock, and clear an expired
 * tap's continuous-play history (the sounding chain broke at the expiry; the
 * dead-tap handover re-clears it as a backstop). */
void ch_phoneme_tick(ch_phoneme_state_t *st, ch_control_t *c, ch_real now);
/* A body/mix change: re-point the live phoneme's table rows at the same IPA rows of
 * `tab` — def, a diphthong's both vowel parts, consonants — without touching
 * tag/hold_end/trill_next/active/sustainable or any gesture timing. A stopped
 * phoneme's release-tail state re-points too (this does not require active==1). An
 * open phoneme's same-tag gestures take the new rows' articulator targets (vowels
 * their whole row — a diphthong's finite first part vs the sustaining part; consonants
 * the new def row's values at the keys each gesture carries, a new NaN removing a
 * stale one), keeping every t0/t1/ramp/strength/tag; the source-control targets
 * (breath/abduction/closure/f0/vibrato), the alveolars' fronted tongue-body constants,
 * the nasal's velum posture and the trill's neutral open halves keep their meaning,
 * and the score is neither cleared nor rebuilt — future ticks/extensions read the new
 * rows. 0, or -1 with the state untouched when a row is missing from `tab` (the bodies
 * share one inventory, so this cannot happen in practice). */
int ch_phoneme_retarget(ch_phoneme_state_t *st, ch_control_t *c, const ch_phon_tab_t *tab);

#endif /* CH_PHONEME_H */
