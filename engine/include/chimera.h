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
 * clocks/PRNGs re-initialised. Pitch and all parameters are kept (the body is fixed;
 * see the body section below).
 * Recovers from anything, including a non-finite output watchdog trip. */
void chimera_reset(Chimera *c);

/* ----------------------------------------------------------------------- body --- */

/* The engine is fixed to the adult male body (the imported male full-physics airway, the
 * male calibrated tables, the 112 Hz speaking pitch): there is no body morphing. The
 * body/gender/age API below exists only so existing hosts keep working, and a future
 * engine with real structures can re-arm it (the per-body plumbing is kept dormant
 * internally). */
typedef enum ChimeraBody {
    CHIMERA_BODY_MALE = 0,
    CHIMERA_BODY_FEMALE = 1,   /* kept for API stability; set_body rejects it */
    CHIMERA_BODY_CHILD = 2,    /* kept for API stability; set_body rejects it */
    CHIMERA_BODY_BLENDED = 3   /* kept for API stability; reads as the fixed male */
} ChimeraBody;

/* Select the body. MALE succeeds as a no-op (the engine is already the fixed male).
 * BLENDED also succeeds as a no-op, representing the current fixed male. FEMALE, CHILD
 * and any other value return CHIMERA_ERR_INVALID with the state untouched. Nothing
 * morphs: a sounding phoneme, the audio state and the pitch are simply unaffected. */
int chimera_set_body(Chimera *c, ChimeraBody body);
/* Always CHIMERA_BODY_MALE (the fixed body; a NULL handle reads as the male too). */
ChimeraBody chimera_get_body(const Chimera *c);

/* Set both former blend controls atomically — compatibility-only in the fixed-male
 * engine: a NULL handle or a non-finite value is rejected with CHIMERA_ERR_INVALID and
 * the state untouched; finite values keep the old accept-and-clamp contract and return
 * CHIMERA_OK while changing nothing (gender/age read 0 whatever was written, and no
 * audio, morph or storage happens). */
int chimera_set_body_mix(Chimera *c, float gender, float age);

/* ---------------------------------------------------------------------- pitch --- */

/* Fundamental frequency in Hz. Must be finite and > 0. Kept across resets and body/mix
 * writes (the default, until chimera_set_pitch, is the male body's 112 Hz speaking
 * pitch). */
int chimera_set_pitch(Chimera *c, float hz);
float chimera_get_pitch(const Chimera *c);

/* ------------------------------------------------------------------ phonemes --- */

/* 1 when chimera_start would accept the symbol. A single ARPAbet phone (optionally with
 * a stress digit, "AH0") or a single IPA symbol ("ɑ", "aɪ", "tʃ", "ʔ"), in the male
 * calibrated tables (the engine's one inventory). */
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

/* The canonical 99-entry phoneme catalog: EVERY form the resolver accepts as one
 * symbol — each calibrated consonant row, each calibrated vowel row (the simple
 * forms), and each composite the resolver expands (the diphthongs "aɪ aʊ ɔɪ eɪ oʊ"
 * and "ɚ" onto "ɝ") — in one stable order shared by the GUI and the AU host, so a
 * selector can never drift from what chimera_start actually plays (no second
 * inventory; the entries are validated against the tables by the engine tests).
 *
 * Order: indices 0..38 are the base-ARPAbet forms in the resolver's own ARPAbet table
 * order (the exact entries the compatibility wrappers below read); 39..98 are the
 * IPA-only forms, grouped as the IPA chart is (stops ʈ ɖ c ɟ q ɢ ʔ, nasals ɱ ɳ ɲ ɴ,
 * fricatives ɸ β ʂ ʐ ç ʝ x ɣ χ ʁ ħ ʕ ɦ ɬ ɮ, affricates ts dz ɕ ʑ tɕ dʑ tʂ dʐ pf,
 * approximants ʋ ɻ ɥ ɰ, laterals ɫ ɭ ʎ, taps/trills ɾ ɽ r ʀ ʙ, vowels a e o y ø œ
 * ɐ ɒ ə ɤ ɨ ɯ, then "ɚ").
 *
 * Canonical IDs: every entry also carries a stable nonzero signed canonical ID
 * (chimera_phoneme_id). Positive IDs are the entries' IPA numbers; the unnumbered
 * composites use logical negatives (the diphthongs aɪ aʊ ɔɪ eɪ oʊ are -1..-5, the
 * unnumbered rhotic ɝ is -6, the unnumbered affricates ts dz tʃ dʒ tɕ dʑ tʂ dʐ pf
 * are -101..-109). This is pure canonical identity for AU/internal mapping tables:
 * it is NOT a protocol mapping and never travels on the pronunciation NRPN wire,
 * whose payloads stay exactly the SHIFTED IPA value (canonical index + 1) and the
 * original one-letter ARPAbet byte (ARPABET dictionary) described below — the
 * dictionary constants and payload semantics do not change with the IDs.
 *
 * Read-only: no allocation, no IO, no instance; every returned string is a stable
 * static literal. Out-of-range indices return NULL (or the documented numeric
 * sentinel: -1, except chimera_phoneme_id's 0, as documented below).
 *
 * Pronunciation NRPN exchange: the dictionary byte hosts transport alongside a
 * selection is one of the two constants below. The IPA dictionary's payload is
 * the canonical index + 1 (1..99, 7-bit — the value 0 is unused and never
 * names a phoneme); the ARPABET
 * dictionary's payload is the original case-sensitive one-letter ARPAbet byte
 * below, unchanged by the shift. */

/* The pronunciation NRPN's IPA dictionary selector: payload = canonical index
 * + 1, 1..chimera_phoneme_count() — the value 0 is unused/invalid and never a
 * phoneme: it must never map to index 0. */
#define CHIMERA_NRPN_DICTIONARY_IPA 127
/* The pronunciation NRPN's ARPABET dictionary selector: payload = the original
 * one-letter ARPAbet byte (chimera_phoneme_arpabet_value). */
#define CHIMERA_NRPN_DICTIONARY_ARPABET 76

/* The catalog's size (99). */
uint32_t chimera_phoneme_count(void);
/* The entry's canonical IPA symbol, UTF-8: the exact NUL-terminated string
 * chimera_start/transition/phoneme_valid accept (a composite's parts resolve through
 * the calibrated rows). Non-NULL, nonempty and unique per entry; NULL out of range. */
const char *chimera_phoneme_ipa(uint32_t index);
/* The entry's base ARPAbet spelling (uppercase ASCII, no stress digit), or NULL when
 * the entry has none (the IPA-only forms 39..98). An ARPAbet dictionary is exactly the
 * non-NULL rows (0..38); NULL also for out-of-range indices. */
const char *chimera_phoneme_arpabet(uint32_t index);
/* The entry's ASCII X-SAMPA spelling — the visible IPA representation for renderers
 * without an IPA font (raylib's default font): pure printable ASCII, nonempty and
 * unique per entry. NULL out of range. */
const char *chimera_phoneme_xsampa(uint32_t index);
/* The canonical index (0..98) of an accepted label: the entry's own IPA symbol or its
 * base ARPAbet spelling (case-exact). Stressed spellings resolve to their base entry
 * with the resolver's two remaps ("AH0" is the schwa "ə" row, "ER0" the r-coloured
 * schwa "ɚ" row) — stress digits never label a catalog row. -1 for NULL, empty,
 * over-long or unknown text. Read-only: no allocation, no IO, no instance. */
int32_t chimera_phoneme_index(const char *ipa_or_base_arpabet);
/* The entry's ORIGINAL case-sensitive one-letter ARPAbet byte (the historical
 * table, in canonical order 0..38: 'a' '@' 'A' 'c' 'W' 'Y' 'E' 'R' 'e' 'I' 'i' 'o'
 * 'O' 'U' 'u' then 'b' 'C' 'd' 'D' 'f' 'g' 'h' 'J' 'k' 'l' 'm' 'n' 'G' 'p' 'r' 's'
 * 'S' 't' 'T' 'v' 'w' 'y' 'z' 'Z' — all 7-bit ASCII, distinct, byte-exact), or -1
 * when the entry has none (the IPA-only forms 39..98) or the index is out of
 * range. Read-only: no allocation, no IO, no instance. */
int32_t chimera_phoneme_arpabet_value(uint32_t index);
/* The canonical index of a one-letter ARPAbet byte — the exact inverse of
 * chimera_phoneme_arpabet_value — or -1 when no entry carries it (any value
 * outside the one-letter table, including everything above the 7-bit range). */
int32_t chimera_phoneme_index_for_arpabet_value(uint32_t value);
/* The entry's canonical phoneme ID (see the catalog section above): a stable
 * nonzero signed identity, unique per entry. Positive IDs are IPA numbers; the
 * unnumbered composites carry logical negatives (diphthongs -1..-5, ɝ -6,
 * affricates -101..-109). Canonical identity only — never a protocol value and
 * never on the NRPN wire (those payloads are the shifted IPA index+1 and the
 * one-letter ARPAbet byte). 0 ONLY for an out-of-range index; no
 * valid entry has ID 0. Read-only: no allocation, no IO, no instance. */
int32_t chimera_phoneme_id(uint32_t index);
/* The canonical index carrying the given ID — the exact inverse of
 * chimera_phoneme_id — or -1 when no entry carries it (including 0, the
 * "invalid" ID). Read-only: no allocation, no IO, no instance. */
int32_t chimera_phoneme_index_for_id(int32_t id);

/* Compatibility view of the canonical catalog's first 39 entries (the base-ARPAbet
 * forms): the count and symbols in the same stable order, so a GUI can list them
 * without duplicating the inventory; chimera_arpabet_symbol(i) is exactly
 * chimera_phoneme_arpabet(i) for i < 39. Read-only: no allocation, no IO, no
 * instance. Every returned symbol is non-NULL, nonempty, unique, uppercase ASCII and
 * passes chimera_phoneme_valid(); stress digits may be appended by the caller ("AH0")
 * and remain valid. IPA text input is unaffected. Out-of-range indices return NULL. */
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
 * this engine's former blend controls, kept for interface stability: the engine is fixed
 * to the adult male, so writing them is accepted and has no effect (they always read 0),
 * and their metadata keeps the 0..1 range with default 0. */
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
 * Sources: the value set. Gender/age are accepted and have no effect (fixed male). */
/* Set a parameter. Non-finite values and bad enums are rejected; finite values outside
 * the parameter's range are clamped into it. Gender/age keep that validation contract
 * but change nothing (see the body section above). */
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
