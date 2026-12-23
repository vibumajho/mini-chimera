/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * mini-chimera-nrpn-poc: public C API of the Chimera speech-synthesis engine port.
 *
 * A single-voice articulatory synthesizer (the full-physics literal CHIMERA voice path of
 * fm-1-chimera-vocal; see engine/NOTICE.md for the imported, MIT-licensed sources). The
 * engine does no IO of its own: the caller renders mono frames at the fixed sample rate
 * CHIMERA_SAMPLE_RATE into arbitrary buffers.
 *
 * Live hold model: chimera_start() opens one phoneme (a single ARPAbet phone or IPA
 * symbol); vowels and sustainable consonants hold until chimera_stop(), which adds the
 * release behaviour (a stop's aspiration, an affricate's fricative release). Taps end
 * intrinsically; trills are scheduled incrementally. chimera_transition() moves the
 * sounding phoneme to a new one mid-note with co-articulation (no stop, no gate
 * change; the outgoing stop/affricate plays its release under its old tag at every
 * live handover — a voiceless stop aspirating fully only into a vowel when the stop
 * itself was not immediately preceded by "s", as in s→k→vowel), where
 * chimera_start() would retrigger. There is no word/phrase/sentence scheduling and no
 * host-clock IO: synthesis time advances only as chimera_render() is called, so the
 * caller owns time.
 *
 * All functions are instance-local and deterministic: two instances driven identically
 * produce identical output. Everything is guarded: invalid symbols, non-finite values
 * and bad enums return an error instead of poisoning the voice; finite out-of-range
 * parameter values are clamped into range.
 */
#ifndef CHIMERA_H
#define CHIMERA_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Fixed for this proof of concept (the imported male full-physics airway is built for it). */
#define CHIMERA_SAMPLE_RATE 44100

/* Error codes: functions returning int return CHIMERA_OK (0) or a negative error. */
#define CHIMERA_OK 0
#define CHIMERA_ERR_INVALID (-1)    /* NULL handle, bad enum/range, unknown phoneme symbol */
#define CHIMERA_ERR_NONFINITE (-2)  /* a render produced non-finite samples; buffer zeroed */

/* ------------------------------------------------------------------ lifecycle --- */

typedef struct Chimera Chimera;   /* opaque */

Chimera *chimera_create(void);
void chimera_destroy(Chimera *c);
/* Back to the rest state: neutral articulation, no phoneme, gate closed, internal
 * clocks/PRNGs re-initialised. Pitch, body/mix and all parameters are kept.
 * Recovers from anything, including a non-finite output watchdog trip. */
void chimera_reset(Chimera *c);

/* ----------------------------------------------------------------------- body --- */

typedef enum ChimeraBody {
    CHIMERA_BODY_MALE = 0,
    CHIMERA_BODY_FEMALE = 1,
    CHIMERA_BODY_CHILD = 2,
    CHIMERA_BODY_BLENDED = 3   /* read-only result of a gender/age mix; set_body keeps the mix */
} ChimeraBody;

/* Switch the body: the anatomy's geometry, the control's body scale and the calibrated
 * phoneme tables follow. The airway's physics topology is the shared male one at
 * CHIMERA_SAMPLE_RATE (principal's decision for this PoC). MALE/FEMALE/CHILD set the mix
 * to that whole body; BLENDED keeps the current gender/age mix. The change is a seamless
 * morph: a sounding phoneme keeps sounding (its table rows and its gestures follow the
 * new body's calibrated tables, timing untouched), a release tail keeps playing, and the
 * audio state — pressures, glottis phase, gate, pitch glide, score timing — is
 * preserved; a same-value write changes nothing at all. An explicitly set pitch is
 * preserved; otherwise the pitch follows the new body. */
int chimera_set_body(Chimera *c, ChimeraBody body);
ChimeraBody chimera_get_body(const Chimera *c);

/* Set both blend controls atomically: gender 0 male -> 1 female, age 0 adult ->
 * 1 child. Finite values are clamped to 0..1; both are stored and the mix morphs
 * exactly once — the same effect as the individual gender/age changes: a sounding
 * phoneme keeps sounding (a seamless morph through the new mix's tables), the audio
 * state is preserved, and an explicitly set pitch and all source parameters are kept.
 * A same-value write changes nothing. A NULL handle or a non-finite value is rejected
 * with the state untouched. */
int chimera_set_body_mix(Chimera *c, float gender, float age);

/* ---------------------------------------------------------------------- pitch --- */

/* Fundamental frequency in Hz. Must be finite and > 0. Kept across body/mix changes
 * (until then the pitch follows the body's speaking pitch: male 112, female 205,
 * child 250 Hz, blended as their weighted mean). */
int chimera_set_pitch(Chimera *c, float hz);
float chimera_get_pitch(const Chimera *c);

/* ------------------------------------------------------------------ phonemes --- */

/* 1 when chimera_start would accept the symbol. A single ARPAbet phone (optionally with
 * a stress digit, "AH0") or a single IPA symbol ("ɑ", "aɪ", "tʃ", "ʔ"), in the current
 * body's calibrated tables. */
int chimera_phoneme_valid(const char *single_arpabet_or_ipa);
/* Open a phoneme. Any previous phoneme is stopped first (with its release behaviour).
 * 0 on success, negative on an invalid symbol (the engine state is then untouched). */
int chimera_start(Chimera *c, const char *single_arpabet_or_ipa);
/* Move the sounding phoneme to a new one inside the same note: co-articulation, not
 * a retrigger. While a phoneme sounds, its gestures ramp out at the current score
 * clock and the new phoneme's take over — the voice gate is never touched, so pitch,
 * pressure, glottis phase, articulator motion and the audio continue seamlessly
 * through the handover. The outgoing stop/affricate plays its release at the handover
 * under its own tag, at every live boundary (into a vowel or into another closure
 * alike): a voiceless stop aspirates fully only when the new phoneme is a vowel and
 * the OUTGOING stop was not itself immediately preceded by "s" — the history
 * describes the stop's own predecessor (s→k→vowel de-aspirates the k), never the
 * incoming vowel's — every other stop boundary (into a consonant or closure, or out
 * of an "s"-preceded stop) takes the short unaspirated release; voiced stops use
 * their short release and affricates their fricative release, as on stop. This
 * one-bit "previous phoneme" context exists only within continuous play: it is
 * cleared by chimera_start, chimera_stop, a tap's expiry during rendering, a handover
 * from an already-finished tap (which hands over with no release behaviour), and by
 * chimera_reset. The new phoneme is
 * installed fresh (new tag, gestures, rows, hold span) and then behaves normally: its
 * stop adds its own release, taps end intrinsically, trills schedule their bursts.
 * With no phoneme sounding this is exactly chimera_start — which differs by stopping
 * and releasing the previous phoneme (a note retrigger). 0 on success, negative on an
 * invalid symbol (the engine state is then untouched). */
int chimera_transition(Chimera *c, const char *single_arpabet_or_ipa);
/* Close the current phoneme: its gestures release and the release behaviour plays
 * (voiceless stops aspirate, affricates release through their fricative). */
void chimera_stop(Chimera *c);
/* 1 while a phoneme is sounding (held, or still within a tap's intrinsic span). */
int chimera_is_started(const Chimera *c);

/* -------------------------------------------------------------------- catalog --- */

/* The base ARPAbet symbols the resolver accepts (39), in a stable order (the resolver's
 * own table order, so a GUI can list them without duplicating the inventory). Read-only:
 * no allocation, no IO, no instance. Every returned symbol is non-NULL, nonempty,
 * unique, uppercase ASCII and passes chimera_phoneme_valid(); stress digits may be
 * appended by the caller ("AH0") and remain valid. IPA text input is unaffected.
 * Out-of-range indices return NULL. */
uint32_t chimera_arpabet_count(void);
const char *chimera_arpabet_symbol(uint32_t index);

/* ------------------------------------------------------- phoneme metadata --- */

/* What a resolved symbol is: its manner category and whether the live-hold model
 * sustains it. Derived from the same calibrated tables the engine plays (no
 * second, symbol-specific inventory), so an ARPAbet symbol and its IPA
 * equivalent always agree. Sustained: vowels and diphthongs, nasals, fricatives,
 * approximants, laterals and trills hold until stop. Stops and affricates are
 * NOT sustained: their closures hold and their releases articulate (aspiration /
 * fricative release), which a GUI can describe as hold/release. Taps are
 * momentary. The glottal category covers the sustained open/breathy "h"/"ɦ" and
 * the momentary glottal stop "ʔ". */
typedef enum ChimeraPhonemeCategory {
    CHIMERA_PHONEME_VOWEL,
    CHIMERA_PHONEME_NASAL,
    CHIMERA_PHONEME_FRICATIVE,
    CHIMERA_PHONEME_APPROXIMANT,
    CHIMERA_PHONEME_LATERAL,
    CHIMERA_PHONEME_STOP,
    CHIMERA_PHONEME_AFFRICATE,
    CHIMERA_PHONEME_TAP,
    CHIMERA_PHONEME_TRILL,
    CHIMERA_PHONEME_GLOTTAL
} ChimeraPhonemeCategory;

typedef struct {
    ChimeraPhonemeCategory category;
    int sustained;           /* 1: holds until stop; 0: momentary (taps, the glottal
                              * stop) or a hold/release closure (stops, affricates) */
} ChimeraPhonemeInfo;

/* One symbol's metadata (see chimera_phoneme_valid for the accepted symbols: a
 * single ARPAbet phone, optionally with a stress digit, or a single IPA symbol
 * — both work, including every catalog entry). 0 (CHIMERA_OK) and *out filled on
 * success; CHIMERA_ERR_INVALID for a NULL symbol/out or an unknown symbol.
 * Read-only: no instance, no allocation, no IO. */
int chimera_phoneme_info(const char *symbol, ChimeraPhonemeInfo *out);

/* A category's stable display name (lowercase ASCII, no spaces: "vowel",
 * "nasal", ...), for GUI listing and logs. NULL for any value outside the
 * enum. */
const char *chimera_phoneme_category_name(ChimeraPhonemeCategory category);

/* ------------------------------------------------------------------ rendering --- */

/* Render frame_count mono frames (CHIMERA_SAMPLE_RATE, float) into out_frames, an
 * arbitrary caller buffer. Internal control steps and chunking are handled here: any
 * frame_count works. Returns CHIMERA_OK, or CHIMERA_ERR_NONFINITE after zeroing the
 * whole buffer if the physics ever produced a non-finite sample (chimera_reset recovers). */
int chimera_render(Chimera *c, float *out_frames, uint32_t frame_count);

/* ---------------------------------------------------------------- parameters --- */

/* Source controls and the 17 articulators (in ch_tract.h ArticKey order). Gender/age are
 * the 0..1 blend controls (0 male/adult -> 1 female/child); they scale the anatomy, the
 * glottis and the calibrated phoneme tables together. */
typedef enum ChimeraParameter {
    CHIMERA_PARAM_GENDER = 0,
    CHIMERA_PARAM_AGE,
    CHIMERA_PARAM_GLIDE,
    CHIMERA_PARAM_PRESSURE,
    CHIMERA_PARAM_BREATHINESS,
    CHIMERA_PARAM_TENSION,
    CHIMERA_PARAM_FRY,
    CHIMERA_PARAM_ROUGHNESS,
    CHIMERA_PARAM_VIBRATO_DEPTH,
    CHIMERA_PARAM_VIBRATO_RATE,
    CHIMERA_PARAM_DRIFT,
    CHIMERA_PARAM_BRIGHTNESS,
    /* articulators, ch_tract.h order: */
    CHIMERA_PARAM_JAW,
    CHIMERA_PARAM_TONGUE_BODY_X,
    CHIMERA_PARAM_TONGUE_BODY_Y,
    CHIMERA_PARAM_TONGUE_TIP_X,
    CHIMERA_PARAM_TONGUE_TIP_Y,
    CHIMERA_PARAM_TONGUE_TIP_CURL,
    CHIMERA_PARAM_TONGUE_ROOT,
    CHIMERA_PARAM_LIP_APERTURE,
    CHIMERA_PARAM_LIP_PROTRUSION,
    CHIMERA_PARAM_LIP_WIDTH,
    CHIMERA_PARAM_LABIODENTAL,
    CHIMERA_PARAM_VELUM,
    CHIMERA_PARAM_LARYNX,
    CHIMERA_PARAM_EPILARYNX,
    CHIMERA_PARAM_VENTRICULAR,
    CHIMERA_PARAM_LATERAL,
    CHIMERA_PARAM_DORSUM,
    CHIMERA_PARAM_COUNT
} ChimeraParameter;

const char *chimera_parameter_name(ChimeraParameter p);
const char *chimera_parameter_unit(ChimeraParameter p);
void chimera_parameter_range(ChimeraParameter p, float *min_out, float *max_out);
float chimera_parameter_default(ChimeraParameter p);
float chimera_get_parameter(const Chimera *c, ChimeraParameter p);
/* Articulators: the value set (the articulator's target; the physics then follows it —
 * the tongue tip's target follows its rest position unless a phoneme holds it).
 * Sources/gender/age: the value set. */
/* Set a parameter. Non-finite values and bad enums are rejected; finite values outside
 * the parameter's range are clamped into it. Gender/age changes morph the mix in place
 * (the same seamless morph as chimera_set_body_mix: a sounding phoneme keeps sounding;
 * pitch is preserved). */
int chimera_set_parameter(Chimera *c, ChimeraParameter p, float value);

/* ----------------------------------------------------------------------- head --- */

#define CHIMERA_HEAD_POINTS 320

typedef struct { float x, y; } ChimeraPoint;
typedef struct {
    ChimeraPoint points[CHIMERA_HEAD_POINTS];
    int count;
} ChimeraPath;

typedef struct {
    ChimeraPath skin, airway, tongue, nasal, skull, brain, sulcus;
    ChimeraPath upper_lip, lower_lip, velum, palate, jaw, upper_teeth, lower_teeth;
    ChimeraPath trachea[2];
    ChimeraPoint vertebrae[9][2];
    int vertebrae_count;
    ChimeraPoint eye_center;
    float eye_rx, eye_ry;
} ChimeraHead;

/* The 2D midsagittal head (CHIMERA's profile view; body cm, x forward, y up, the glottis
 * near the origin) for the current articulation. Built through a separate drawing tract
 * state; the audio tract never runs its draw work. All counts are <= CHIMERA_HEAD_POINTS
 * and every point is validated finite: if the built head contained a non-finite value,
 * the output is zeroed and CHIMERA_ERR_NONFINITE is returned. */
int chimera_build_head(Chimera *c, ChimeraHead *out);

#ifdef __cplusplus
}
#endif

#endif /* CHIMERA_H */
