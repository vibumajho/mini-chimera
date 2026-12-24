/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * mini-chimera-nrpn-poc engine: the public API over the imported full-physics CHIMERA
 * voice (see engine/NOTICE.md for the imported sources and every port modification).
 *
 * Wiring (all over the imported MIT files' documented contracts):
 *   - the airway's physics topology is the generated shared male full-physics one
 *     (voice_male.h vm_setup, 44100 Hz, 46 nodes / 45 branches) for every body.
 *     apply_mix_reset (create and chimera_reset) reconstructs it, scaling only the
 *     glottis port with the body (port_len = 0.3·k, port_slit = 1.4·k, CHIMERA's
 *     functional relations; every other constant stays the male one); the body/mix
 *     changes morph in place instead (apply_mix_preserve): the tables, the anatomy's
 *     landmarks, the port scaling and the control's body scale and source pitch are
 *     re-derived while the audio state and any sounding phoneme continue;
 *   - the anatomy (ch_tract_t) is set up per body or per gender/age mix from
 *     voice_bodies.h's CH_BODIES (body-scaled geometry, male indices — they describe the
 *     shared topology), and ch_control_step drives it; ch_tract_targets feeds ch_block;
 *   - ch_phoneme.c (extracted from ch_speech.c) turns one symbol into a live gestural
 *     hold on ch_control's score, released by stop or handed to a new phoneme
 *     mid-note by chimera_transition (the old tag ramps out; the outgoing
 *     stop/affricate releases under its old tag at every live handover — a voiceless
 *     stop aspirating fully only into a vowel when the stop itself was not
 *     immediately preceded by "s" (s→k→vowel), the one-bit history — and the audio
 *     state continues);
 *   - rendering chunks internally so any caller frame_count works (a control step every
 *     VM_CTRL = 64 samples, as CHIMERA's).
 *
 * No IO, no host-clock access, no allocation outside chimera_create/chimera_destroy:
 * every working buffer (block staging, blend tables, the drawing tract, the head
 * profile) lives in the instance. All external values are guarded; a non-finite render
 * zeroes the caller's buffer and returns CHIMERA_ERR_NONFINITE (chimera_reset recovers).
 */
#include "chimera.h"

#include "chimera_internal.h"

#include "voice_bodies.h"
#include "voice_male.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>

/* ch_control.c's DEFAULT_SOURCE (VoiceSource order: f0, glide, pressure, breathiness,
 * tension, fry, roughness, vibrato_depth, vibrato_rate, drift, voiced, brightness) */
static const ch_source_t CH_SOURCE_DEFAULT = {110.0, 0.06, 8.0, 0.15, 0.5, 0.0, 0.1, 0.0, 6.0, 5.0, 1, 0.25};

/* the pitch guard's ceiling (Hz): f0 > 0 is the contract; absurd values are rejected */
#define CH_PITCH_MAX 10000.0

/* (struct Chimera lives in chimera_internal.h, shared with the scenario tests) */

/* ------------------------------------------------------------------ the mix --- */

/* the mix's body weights: male, female, child (gender 0 male -> 1 female, age 0 adult -> 1 child) */
static void mix_weights(const Chimera *c, double w[3])
{
    w[0] = (1.0 - c->gender) * (1.0 - c->age);
    w[1] = c->gender * (1.0 - c->age);
    w[2] = c->age;
}

/* the whole body the mix currently is (-1: a real blend) */
static int whole_body(const Chimera *c)
{
    double w[3];
    int b, nearest = 0;
    mix_weights(c, w);
    for (b = 1; b < 3; b++)
        if (w[b] > w[nearest])
            nearest = b;
    return w[nearest] >= 1.0 - 1e-9 ? nearest : -1;
}

/* the mix-driven tables and geometry, shared by both paths below: the calibrated
 * tables (a whole body's statics, or the blend in instance storage) and the mix's
 * body scale, anatomy blends and default pitch */
static void mix_tables(Chimera *c, double *scale, double *pharynx, double *tongue_r,
                       double *lip_w, double *f0)
{
    const ch_body_t *B = CH_BODIES;
    double w[3];
    int whole = whole_body(c);

    mix_weights(c, w);
    if (whole >= 0) {
        *scale = B[whole].scale;
        *pharynx = B[whole].pharynx;
        *tongue_r = B[whole].tongue_radius;
        *lip_w = B[whole].lip_width;
        *f0 = B[whole].f0;
        c->tab = *ch_phoneme_tab(whole);
    } else {
        ch_real bw[3];
        int b;
        *scale = *pharynx = *tongue_r = *lip_w = *f0 = 0;
        for (b = 0; b < 3; b++) {
            *scale += w[b] * B[b].scale;
            *pharynx += w[b] * B[b].pharynx;
            *tongue_r += w[b] * B[b].tongue_radius;
            *lip_w += w[b] * B[b].lip_width;
            *f0 += w[b] * B[b].f0;
            bw[b] = (ch_real)w[b];
        }
        ch_phoneme_blend(bw, c->phon_store, c->vow_store, &c->tab);
    }
}

/* the full rebuild (chimera_create and chimera_reset): the caller's source settings and
 * an explicit pitch survive, everything else starts fresh — the shared male topology is
 * reconstructed and re-landed on the neutral shape, the control and the phoneme state
 * are re-initialised and the audio state is zeroed, so nothing of a previous state
 * (a phoneme, a score, corrupted geometry) survives. */
static void apply_mix_reset(Chimera *c)
{
    double scale, pharynx, tongue_r, lip_w, f0;
    ch_source_t src = c->user_source;

    mix_tables(c, &scale, &pharynx, &tongue_r, &lip_w, &f0);
    if (!c->pitch_explicit)
        c->pitch = f0;

    /* reconstruct the shared male full-physics topology on every reset (44100 Hz
     * nodes, branches, ports, gains and constants, voice_male.h): nothing of a previous
     * state survives a body change or a reset, so corrupted geometry cannot accumulate */
    vm_setup(&c->voice, &c->tract);
    /* the approved body scaling of the glottis port (CHIMERA's functional relations,
     * port_len = 0.3·k and port_slit = 1.4·k, k the body's scale); every other constant
     * stays the shared male one */
    c->voice.port_len[c->voice.glottis_port] = (ch_real)(0.3 * scale);
    c->voice.port_slit[c->voice.glottis_port] = (ch_real)(1.4 * scale);

    /* the anatomy: vm_setup left the male settings on the audio tract (its indices
     * describe the shared topology); re-derive its landmarks with the blended geometry.
     * The drawing tract gets its own full setup. */
    ch_tract_init(&c->tract, (ch_real)scale, (ch_real)pharynx, (ch_real)tongue_r, (ch_real)lip_w);
    body_tract_setup(&c->draw_tract, &CH_BODIES[0]);
    ch_tract_init(&c->draw_tract, (ch_real)scale, (ch_real)pharynx, (ch_real)tongue_r, (ch_real)lip_w);
    c->draw_tract.draw = 1;   /* only the drawing tract ever runs the draw work */

    ch_control_init(&c->ctrl, CHIMERA_SAMPLE_RATE, VM_CTRL, (ch_real)scale);
    src.f0 = (ch_real)c->pitch;
    c->user_source = src;
    ch_control_set_source(&c->ctrl, &src);

    /* the network starts shaped as the neutral anatomy: the topology's built-in areas are
     * a held vowel's, and a glide to neutral would inject a shape-change transient at
     * create/reset (the volume source makes area motion audible). Compute the neutral
     * areas (apply with dt 0: no slew) and land the network's tract nodes on them, so the
     * first control block targets exactly the state it starts from. */
    {
        uint32_t k;
        for (k = 0; k < c->voice.n; k++) {
            c->area_t[k] = c->voice.area[k];
            c->amin_t[k] = c->voice.amin[k];
            c->dx_t[k] = c->voice.dx[k];
        }
        for (k = 0; k < c->voice.nb; k++)
            c->port_t[k] = c->voice.port_area[k];
        ch_tract_apply(&c->tract, c->ctrl.x, 0);
        ch_tract_targets(&c->tract, c->area_t, c->amin_t, c->dx_t, c->port_t);
        for (k = 0; k < c->voice.n; k++) {
            ch_real a = c->area_t[k], d = c->dx_t[k];
            c->voice.area[k] = a;
            c->voice.amin[k] = c->amin_t[k];
            c->voice.dx[k] = d;
            /* the derived dynamic geometry must match the landed shape exactly, or the
             * volume source injects a shape-change transient at rest (the same
             * derivations airway/network.rs step() makes each sample: inv_a over the
             * 1e-6 floor, vol = max(area, min_node_area)·dx) */
            c->voice.inv_a[k] = R(1.0) / (a > R(1e-6) ? a : R(1e-6));
            c->voice.vol[k] = (a > c->voice.min_node_area ? a : c->voice.min_node_area) * d;
        }
        /* the current port areas follow the landed state (the velum's port is closed at
         * the neutral posture); the glottis port is closed at rest — the glottis drives
         * it from the first rendered sample, but rest must be exact even before that */
        for (k = 0; k < c->voice.nb; k++)
            c->voice.port_area[k] = c->port_t[k];
        c->voice.port_area[c->voice.glottis_port] = 0;
    }

    ch_phoneme_init(&c->phon);
    ch_init_state(&c->voice);
    c->step_left = 0;
}

/* the seamless morph (every body/gender/age/mix change while running): the tables, the
 * anatomy's landmarks, the glottis port scaling and the control's body scale and source
 * pitch are re-derived, but the shared topology is not rebuilt and no audio state is
 * reset — the network's pressures, branch flows, wall state and glottis phase, the
 * control's clock, score, articulator positions/velocities, gate and pitch glide, and
 * the live phoneme (its table rows re-pointed by IPA, its same-tag gestures re-targeted
 * to the new rows) all continue, so a sounding phoneme keeps sounding. The default
 * pitch follows the new mix; an explicit pitch is kept. */
static void apply_mix_preserve(Chimera *c)
{
    double scale, pharynx, tongue_r, lip_w, f0;
    ch_source_t src = c->user_source;

    mix_tables(c, &scale, &pharynx, &tongue_r, &lip_w, &f0);
    if (!c->pitch_explicit)
        c->pitch = f0;

    /* the glottis port follows the body's scale; the topology itself is unchanged, so
     * its pressures, flows and wall state survive untouched */
    c->voice.port_len[c->voice.glottis_port] = (ch_real)(0.3 * scale);
    c->voice.port_slit[c->voice.glottis_port] = (ch_real)(1.4 * scale);

    /* the anatomy's landmarks re-derive at the blended geometry (its airway facts are
     * the shared male ones, already in place); the drawing tract gets its own setup.
     * The audio tract's current areas glide to the new shape through ch_block. */
    ch_tract_init(&c->tract, (ch_real)scale, (ch_real)pharynx, (ch_real)tongue_r, (ch_real)lip_w);
    body_tract_setup(&c->draw_tract, &CH_BODIES[0]);
    ch_tract_init(&c->draw_tract, (ch_real)scale, (ch_real)pharynx, (ch_real)tongue_r, (ch_real)lip_w);
    c->draw_tract.draw = 1;   /* only the drawing tract ever runs the draw work */

    /* the control keeps its clock, score, articulators, gate and pitch glide; only the
     * body scale and the (possibly re-defaulted) source pitch change */
    c->ctrl.k = (ch_real)scale;
    src.f0 = (ch_real)c->pitch;
    c->user_source = src;
    ch_control_set_source(&c->ctrl, &src);

    /* the live phoneme follows the new tables (a sounding phoneme keeps sounding; a
     * release tail's rows re-point too) */
    ch_phoneme_retarget(&c->phon, &c->ctrl, &c->tab);
}

/* --------------------------------------------------------------- lifecycle --- */

Chimera *chimera_create(void)
{
    Chimera *c = (Chimera *)calloc(1, sizeof *c);
    if (!c)
        return NULL;
    c->user_source = CH_SOURCE_DEFAULT;
    c->gender = 0.0;
    c->age = 0.0;
    c->pitch_explicit = 0;
    c->pitch = CH_BODIES[0].f0;
    apply_mix_reset(c);   /* (re)builds the shared male topology and everything the mix drives */
    return c;
}

void chimera_destroy(Chimera *c)
{
    free(c);
}

void chimera_reset(Chimera *c)
{
    if (!c)
        return;
    apply_mix_reset(c);   /* neutral articulation, closed gate, fresh clocks and PRNGs */
}

/* -------------------------------------------------------------------- body --- */

int chimera_set_body(Chimera *c, ChimeraBody body)
{
    double gender = 0.0, age = 0.0;
    if (!c)
        return CHIMERA_ERR_INVALID;
    switch (body) {
    case CHIMERA_BODY_MALE:
        gender = 0.0;
        age = 0.0;
        break;
    case CHIMERA_BODY_FEMALE:
        gender = 1.0;
        age = 0.0;
        break;
    case CHIMERA_BODY_CHILD:
        gender = 0.0;
        age = 1.0;
        break;
    case CHIMERA_BODY_BLENDED:
        gender = c->gender;   /* keep the current gender/age mix */
        age = c->age;
        break;
    default:
        return CHIMERA_ERR_INVALID;
    }
    if (gender == c->gender && age == c->age)
        return CHIMERA_OK;   /* a same-value write: nothing to morph */
    c->gender = gender;
    c->age = age;
    apply_mix_preserve(c);
    return CHIMERA_OK;
}

ChimeraBody chimera_get_body(const Chimera *c)
{
    int whole;
    if (!c)
        return CHIMERA_BODY_MALE;
    whole = whole_body(c);
    return whole >= 0 ? (ChimeraBody)whole : CHIMERA_BODY_BLENDED;
}

/* the two mix controls together, one morph (chimera_set_parameter(GENDER/AGE) twice
 * would morph twice); NULL/non-finite rejected before anything changes; a same-value
 * write is a no-op */
int chimera_set_body_mix(Chimera *c, float gender, float age)
{
    if (!c || !isfinite(gender) || !isfinite(age))
        return CHIMERA_ERR_INVALID;
    if (gender < 0.0f)
        gender = 0.0f;
    else if (gender > 1.0f)
        gender = 1.0f;
    if (age < 0.0f)
        age = 0.0f;
    else if (age > 1.0f)
        age = 1.0f;
    if ((double)gender == c->gender && (double)age == c->age)
        return CHIMERA_OK;   /* a same-value write: nothing to morph */
    c->gender = (double)gender;
    c->age = (double)age;
    apply_mix_preserve(c);
    return CHIMERA_OK;
}

/* ------------------------------------------------------------------- pitch --- */

int chimera_set_pitch(Chimera *c, float hz)
{
    if (!c || !isfinite(hz) || hz <= 0.0f || hz > CH_PITCH_MAX)
        return CHIMERA_ERR_INVALID;
    c->pitch = (double)hz;
    c->pitch_explicit = 1;
    c->user_source.f0 = (ch_real)hz;
    c->ctrl.source.f0 = (ch_real)hz;
    ch_control_set_source(&c->ctrl, &c->ctrl.source);
    return CHIMERA_OK;
}

float chimera_get_pitch(const Chimera *c)
{
    return c ? (float)c->pitch : 0.0f;
}

/* ---------------------------------------------------------------- phonemes --- */

int chimera_phoneme_valid(const char *sym)
{
    /* a throwaway resolve against a static whole-body table: validity does not depend on
     * the instance's blend (the same inventory in each body) */
    ch_phoneme_ref_t ref;
    return ch_phoneme_resolve(ch_phoneme_tab(0), sym, &ref) ? 1 : 0;
}

int chimera_start(Chimera *c, const char *sym)
{
    if (!c)
        return CHIMERA_ERR_INVALID;
    return ch_phoneme_start(&c->phon, &c->ctrl, &c->tab, sym, c->ctrl.clock) == 0 ? CHIMERA_OK : CHIMERA_ERR_INVALID;
}

/* the mid-note handover (chimera.h's contract): the score clock is the handover
 * instant; the audio state is not touched by the engine here */
int chimera_transition(Chimera *c, const char *sym)
{
    if (!c)
        return CHIMERA_ERR_INVALID;
    return ch_phoneme_transition(&c->phon, &c->ctrl, &c->tab, sym, c->ctrl.clock) == 0 ? CHIMERA_OK
                                                                                       : CHIMERA_ERR_INVALID;
}

void chimera_stop(Chimera *c)
{
    if (c)
        ch_phoneme_stop(&c->phon, &c->ctrl, c->ctrl.clock);
}

int chimera_is_started(const Chimera *c)
{
    return c ? ch_phoneme_started(&c->phon, c->ctrl.clock) : 0;
}

/* -------------------------------------------------------------------- catalog --- */

/* the resolver's own ARPAbet table (ch_phoneme.c), read-only: no allocation, no IO,
 * no instance; stable order; NULL out of range. Compatibility view: these are exactly
 * the canonical catalog's first 39 rows (validated by the catalog scenario). */
uint32_t chimera_arpabet_count(void)
{
    return ch_phoneme_arpa_count();
}

const char *chimera_arpabet_symbol(uint32_t index)
{
    return ch_phoneme_arpa_symbol(index);
}

/* The canonical catalog: every simple form the calibrated tables hold (71 consonant
 * rows + 22 vowel rows) and every composite the resolver expands (5 diphthongs +
 * "ɚ"), 99 entries in the stable order chimera.h documents — the shared mapping of
 * the standalone/AU selectors and the pronunciation NRPN dictionaries. The first 39
 * rows are the resolver's ARPAbet table order (their ARPAbet spellings and IPAs
 * match ch_phoneme_arpa_* and the resolver's own mapping, proven by the tests), and
 * they carry the ORIGINAL case-sensitive one-letter ARPAbet byte (the historical
 * table — the ARPABET dictionary's NRPN payload, unchanged by the protocol
 * shift; the IPA dictionary's payload is the canonical index + 1, so no other
 * mapping exists there). The IPA-only rows
 * 39..98 carry -1 there.
 *
 * The id column is a SEPARATE mapping from the wire values above: each row's
 * canonical phoneme ID (chimera_phoneme_id), a stable nonzero identity unique
 * across the catalog — positive IDs are the entries' IPA numbers, the unnumbered
 * composites carry logical negatives (diphthongs aɪ aʊ ɔɪ eɪ oʊ -1..-5, ɝ -6,
 * affricates ts dz tʃ dʒ tɕ dʑ tʂ dʐ pf -101..-109). It is AU/internal canonical
 * identity only: never a protocol value, never a NRPN payload — the dictionary
 * selectors (127/76), the IPA dictionary's SHIFTED payload (canonical index + 1,
 * with 0 unused and never a phoneme) and the ARPABET
 * dictionary's one-letter byte are exactly as before and stay untouched by it.
 * The tests transcribe the id column independently and pin uniqueness, nonzero
 * and the exact reverse mapping.
 *
 * Static literals only: the accessors are read-only with no allocation, IO or
 * instance, and every string is stable for the process lifetime. The engine tests
 * derive the entry set from the actual male tables (ch_phoneme_tab(0)) plus
 * ch_phoneme.c's expansion set, so a supported form cannot be silently omitted. */
typedef struct {
    const char *ipa;     /* canonical UTF-8 symbol, exactly what the resolver accepts */
    const char *xsampa;  /* ASCII X-SAMPA (raylib-default-font display form) */
    const char *arpabet; /* base ARPAbet spelling, or NULL for an IPA-only form */
    int32_t arpabet_value; /* the original one-letter ARPAbet byte, or -1 (IPA-only) */
    int32_t id;          /* canonical phoneme ID: nonzero, unique; NOT a wire value */
} ch_catalog_t;

static const ch_catalog_t CH_CATALOG[] = {
    /* 0..14: the ARPAbet vowels (the simple rows, then the composite diphthongs) */
    {"\xc9\x91", "A", "AA", 'a', 305},      /* ɑ */
    {"\xc3\xa6", "{", "AE", '@', 325},      /* æ */
    {"\xca\x8c", "V", "AH", 'A', 314},      /* ʌ */
    {"\xc9\x94", "O", "AO", 'c', 306},      /* ɔ */
    {"a\xca\x8a", "aU", "AW", 'W', -2},     /* aʊ */
    {"a\xc9\xaa", "aI", "AY", 'Y', -1},     /* aɪ */
    {"\xc9\x9b", "E", "EH", 'E', 303},      /* ɛ */
    {"\xc9\x9d", "3`", "ER", 'R', -6},      /* ɝ */
    {"e\xc9\xaa", "eI", "EY", 'e', -4},     /* eɪ */
    {"\xc9\xaa", "I", "IH", 'I', 319},      /* ɪ */
    {"i", "i", "IY", 'i', 301},
    {"o\xca\x8a", "oU", "OW", 'o', -5},     /* oʊ */
    {"\xc9\x94\xc9\xaa", "OI", "OY", 'O', -3}, /* ɔɪ */
    {"\xca\x8a", "U", "UH", 'U', 321},      /* ʊ */
    {"u", "u", "UW", 'u', 308},
    /* 15..38: the ARPAbet consonants */
    {"b", "b", "B", 'b', 102},
    {"t\xca\x83", "tS", "CH", 'C', -103},   /* tʃ */
    {"d", "d", "D", 'd', 104},
    {"\xc3\xb0", "D", "DH", 'D', 131},      /* ð */
    {"f", "f", "F", 'f', 128},
    {"g", "g", "G", 'g', 110},
    {"h", "h", "HH", 'h', 146},
    {"d\xca\x92", "dZ", "JH", 'J', -104},   /* dʒ */
    {"k", "k", "K", 'k', 109},
    {"l", "l", "L", 'l', 155},
    {"m", "m", "M", 'm', 114},
    {"n", "n", "N", 'n', 116},
    {"\xc5\x8b", "N", "NG", 'G', 119},      /* ŋ */
    {"p", "p", "P", 'p', 101},
    {"\xc9\xb9", "r\\", "R", 'r', 151},     /* ɹ */
    {"s", "s", "S", 's', 132},
    {"\xca\x83", "S", "SH", 'S', 134},      /* ʃ */
    {"t", "t", "T", 't', 103},
    {"\xce\xb8", "T", "TH", 'T', 130},      /* θ */
    {"v", "v", "V", 'v', 129},
    {"w", "w", "W", 'w', 170},
    {"j", "j", "Y", 'y', 153},
    {"z", "z", "Z", 'z', 133},
    {"\xca\x92", "Z", "ZH", 'Z', 135},      /* ʒ */
    /* 39..45: IPA-only stops */
    {"\xca\x88", "t`", NULL, -1, 105},     /* ʈ */
    {"\xc9\x96", "d`", NULL, -1, 106},     /* ɖ */
    {"c", "c", NULL, -1, 107},
    {"\xc9\x9f", "J\\", NULL, -1, 108},    /* ɟ */
    {"q", "q", NULL, -1, 111},
    {"\xc9\xa2", "G\\", NULL, -1, 112},     /* ɢ */
    {"\xca\x94", "?", NULL, -1, 113},      /* ʔ */
    /* 46..49: IPA-only nasals */
    {"\xc9\xb1", "F", NULL, -1, 115},      /* ɱ */
    {"\xc9\xb3", "n`", NULL, -1, 117},     /* ɳ */
    {"\xc9\xb2", "J", NULL, -1, 118},      /* ɲ */
    {"\xc9\xb4", "N\\", NULL, -1, 120},    /* ɴ */
    /* 50..64: IPA-only fricatives */
    {"\xc9\xb8", "p\\", NULL, -1, 126},    /* ɸ */
    {"\xce\xb2", "B", NULL, -1, 127},      /* β */
    {"\xca\x82", "s`", NULL, -1, 136},     /* ʂ */
    {"\xca\x90", "z`", NULL, -1, 137},     /* ʐ */
    {"\xc3\xa7", "C", NULL, -1, 138},      /* ç */
    {"\xca\x9d", "j\\", NULL, -1, 139},    /* ʝ */
    {"x", "x", NULL, -1, 140},
    {"\xc9\xa3", "G", NULL, -1, 141},      /* ɣ */
    {"\xcf\x87", "X", NULL, -1, 142},      /* χ */
    {"\xca\x81", "R", NULL, -1, 143},      /* ʁ */
    {"\xc4\xa7", "X\\", NULL, -1, 144},    /* ħ */
    {"\xca\x95", "?\\", NULL, -1, 145},    /* ʕ */
    {"\xc9\xa6", "h\\", NULL, -1, 147},    /* ɦ */
    {"\xc9\xac", "K", NULL, -1, 148},      /* ɬ */
    {"\xc9\xae", "K\\", NULL, -1, 149},    /* ɮ */
    /* 65..73: IPA-only affricates */
    {"ts", "ts", NULL, -1, -101},
    {"dz", "dz", NULL, -1, -102},
    {"\xc9\x95", "s\\", NULL, -1, 182},    /* ɕ */
    {"\xca\x91", "z\\", NULL, -1, 183},    /* ʑ */
    {"t\xc9\x95", "ts\\", NULL, -1, -105}, /* tɕ */
    {"d\xca\x91", "dz\\", NULL, -1, -106}, /* dʑ */
    {"t\xca\x82", "ts`", NULL, -1, -107},  /* tʂ */
    {"d\xca\x90", "dz`", NULL, -1, -108},  /* dʐ */
    {"pf", "pf", NULL, -1, -109},
    /* 74..77: IPA-only approximants */
    {"\xca\x8b", "P", NULL, -1, 150},     /* ʋ */
    {"\xc9\xbb", "r\\`", NULL, -1, 152},   /* ɻ */
    {"\xc9\xa5", "H", NULL, -1, 171},      /* ɥ */
    {"\xc9\xb0", "M\\", NULL, -1, 154},    /* ɰ */
    /* 78..80: IPA-only laterals */
    {"\xc9\xab", "5", NULL, -1, 209},     /* ɫ */
    {"\xc9\xad", "l`", NULL, -1, 156},     /* ɭ */
    {"\xca\x8e", "L", NULL, -1, 157},      /* ʎ */
    /* 81..85: IPA-only taps and trills */
    {"\xc9\xbe", "4", NULL, -1, 124},      /* ɾ */
    {"\xc9\xbd", "r`", NULL, -1, 125},     /* ɽ */
    {"r", "r", NULL, -1, 122},
    {"\xca\x80", "R\\", NULL, -1, 123},    /* ʀ */
    {"\xca\x99", "B\\", NULL, -1, 121},    /* ʙ */
    /* 86..97: IPA-only simple vowels */
    {"a", "a", NULL, -1, 304},
    {"e", "e", NULL, -1, 302},
    {"o", "o", NULL, -1, 307},
    {"y", "y", NULL, -1, 309},
    {"\xc3\xb8", "2", NULL, -1, 310},      /* ø */
    {"\xc5\x93", "9", NULL, -1, 311},      /* œ */
    {"\xc9\x90", "6", NULL, -1, 324},      /* ɐ */
    {"\xc9\x92", "Q", NULL, -1, 313},      /* ɒ */
    {"\xc9\x99", "@", NULL, -1, 322},      /* ə */
    {"\xc9\xa4", "7", NULL, -1, 315},      /* ɤ */
    {"\xc9\xa8", "1", NULL, -1, 317},      /* ɨ */
    {"\xc9\xaf", "M", NULL, -1, 316},      /* ɯ */
    /* 98: the r-coloured schwa composite ("ɚ" expands onto "ɝ") */
    {"\xc9\x9a", "@`", NULL, -1, 327},     /* ɚ */
};
#define CH_CATALOG_N ((uint32_t)(sizeof CH_CATALOG / sizeof CH_CATALOG[0]))

/* the IPA-column lookup of chimera_phoneme_index (NULL never appears in the column) */
static int32_t catalog_index_of_ipa(const char *ipa)
{
    uint32_t i;
    for (i = 0; i < CH_CATALOG_N; i++)
        if (strcmp(CH_CATALOG[i].ipa, ipa) == 0)
            return (int32_t)i;
    return -1;
}

uint32_t chimera_phoneme_count(void)
{
    return CH_CATALOG_N;
}

const char *chimera_phoneme_ipa(uint32_t index)
{
    return index < CH_CATALOG_N ? CH_CATALOG[index].ipa : NULL;
}

const char *chimera_phoneme_arpabet(uint32_t index)
{
    return index < CH_CATALOG_N ? CH_CATALOG[index].arpabet : NULL;
}

const char *chimera_phoneme_xsampa(uint32_t index)
{
    return index < CH_CATALOG_N ? CH_CATALOG[index].xsampa : NULL;
}

int32_t chimera_phoneme_index(const char *ipa_or_base_arpabet)
{
    char work[16];
    const char *p = ipa_or_base_arpabet;
    size_t n;
    int stress = -1;
    uint32_t i;
    if (!p)
        return -1;
    n = strlen(p);
    if (n == 0 || n >= sizeof work)
        return -1;
    memcpy(work, p, n);
    work[n] = '\0';
    /* an ARPAbet stress digit narrows to base spellings, exactly as the resolver
     * does (a digit on anything else is unknown text) */
    if (n >= 2 && work[n - 1] >= '0' && work[n - 1] <= '2') {
        stress = work[n - 1] - '0';
        work[n - 1] = '\0';
    }
    /* base ARPAbet first (uppercase ASCII, never colliding with an IPA symbol) */
    for (i = 0; i < CH_CATALOG_N; i++)
        if (CH_CATALOG[i].arpabet && strcmp(CH_CATALOG[i].arpabet, work) == 0)
            break;
    if (i < CH_CATALOG_N) {
        /* the resolver's stressed remaps: "AH0" is schwa, "ER0" the r-coloured schwa;
         * any other stress is the base entry (a digit never labels a catalog row) */
        if (stress == 0) {
            if (strcmp(work, "AH") == 0)
                return catalog_index_of_ipa("\xc9\x99");   /* ə */
            if (strcmp(work, "ER") == 0)
                return catalog_index_of_ipa("\xc9\x9a");  /* ɚ */
        }
        return (int32_t)i;
    }
    if (stress >= 0)
        return -1;   /* a stress digit on something that is not ARPAbet */
    return catalog_index_of_ipa(work);
}

int32_t chimera_phoneme_arpabet_value(uint32_t index)
{
    /* -1 both for an IPA-only entry and for an out-of-range index (the one-letter
     * bytes are all 7-bit ASCII, so -1 can never collide with a live value) */
    return index < CH_CATALOG_N ? CH_CATALOG[index].arpabet_value : -1;
}

int32_t chimera_phoneme_index_for_arpabet_value(uint32_t value)
{
    uint32_t i;
    if (value > 0x7f)
        return -1;   /* the one-letter table is 7-bit; anything above is unknown */
    for (i = 0; i < CH_CATALOG_N; i++)
        if (CH_CATALOG[i].arpabet_value == (int32_t)value)
            return (int32_t)i;
    return -1;
}

int32_t chimera_phoneme_id(uint32_t index)
{
    /* 0 only for an out-of-range index: every valid row's canonical ID is nonzero
     * (pinned by the tests, like the rest of the id column) */
    return index < CH_CATALOG_N ? CH_CATALOG[index].id : 0;
}

int32_t chimera_phoneme_index_for_id(int32_t id)
{
    uint32_t i;
    if (id == 0)
        return -1;   /* 0 is the "invalid" ID; no row carries it */
    for (i = 0; i < CH_CATALOG_N; i++)
        if (CH_CATALOG[i].id == id)
            return (int32_t)i;
    return -1;
}

/* -------------------------------------------------------- phoneme metadata --- */

/* One resolved symbol's metadata, read straight off the tables' manner/glottal
 * fields — the same rows the gestures are built from, so the metadata can never
 * drift from what chimera_start actually plays (no second inventory). */
static int phoneme_info_of(const ch_phoneme_ref_t *ref, ChimeraPhonemeInfo *out)
{
    if (ref->is_vowel) {
        out->category = CHIMERA_PHONEME_VOWEL;   /* monophthong, diphthong or r-coloured: holds */
        out->sustained = 1;
        return 0;
    }
    switch (ref->def->manner) {
    case CH_M_STOP:
        out->category = CHIMERA_PHONEME_STOP;
        out->sustained = 0;   /* the closure holds; the release articulates */
        return 0;
    case CH_M_NASAL:
        out->category = CHIMERA_PHONEME_NASAL;
        out->sustained = 1;
        return 0;
    case CH_M_FRICATIVE:
        out->category = CHIMERA_PHONEME_FRICATIVE;
        out->sustained = 1;
        return 0;
    case CH_M_AFFRICATE:
        out->category = CHIMERA_PHONEME_AFFRICATE;
        out->sustained = 0;   /* closure, then the fricative release — never scaled by a hold */
        return 0;
    case CH_M_APPROXIMANT:
        out->category = CHIMERA_PHONEME_APPROXIMANT;
        out->sustained = 1;
        return 0;
    case CH_M_LATERAL:
        out->category = CHIMERA_PHONEME_LATERAL;
        out->sustained = 1;
        return 0;
    case CH_M_TAP:
        out->category = CHIMERA_PHONEME_TAP;
        out->sustained = 0;   /* momentary: ends at its intrinsic span */
        return 0;
    case CH_M_TRILL:
        out->category = CHIMERA_PHONEME_TRILL;
        out->sustained = 1;   /* held: the bursts are scheduled incrementally */
        return 0;
    case CH_M_GLOTTAL:
        out->category = CHIMERA_PHONEME_GLOTTAL;
        out->sustained = ref->def->glottal != CH_G_STOP;   /* h/ɦ hold; the glottal stop does not */
        return 0;
    default:
        return -1;
    }
}

int chimera_phoneme_info(const char *symbol, ChimeraPhonemeInfo *out)
{
    /* a throwaway resolve against a static whole-body table, as chimera_phoneme_valid:
     * the metadata does not depend on the instance's blend (the same inventory in each) */
    ch_phoneme_ref_t ref;
    if (!symbol || !out)
        return CHIMERA_ERR_INVALID;
    if (!ch_phoneme_resolve(ch_phoneme_tab(0), symbol, &ref) || !ref.valid)
        return CHIMERA_ERR_INVALID;
    return phoneme_info_of(&ref, out) == 0 ? CHIMERA_OK : CHIMERA_ERR_INVALID;
}

const char *chimera_phoneme_category_name(ChimeraPhonemeCategory category)
{
    switch (category) {
    case CHIMERA_PHONEME_VOWEL: return "vowel";
    case CHIMERA_PHONEME_NASAL: return "nasal";
    case CHIMERA_PHONEME_FRICATIVE: return "fricative";
    case CHIMERA_PHONEME_APPROXIMANT: return "approximant";
    case CHIMERA_PHONEME_LATERAL: return "lateral";
    case CHIMERA_PHONEME_STOP: return "stop";
    case CHIMERA_PHONEME_AFFRICATE: return "affricate";
    case CHIMERA_PHONEME_TAP: return "tap";
    case CHIMERA_PHONEME_TRILL: return "trill";
    case CHIMERA_PHONEME_GLOTTAL: return "glottal";
    default: return NULL;
    }
}

/* ---------------------------------------------------------------- rendering --- */

int chimera_render(Chimera *c, float *out_frames, uint32_t frame_count)
{
    uint32_t done = 0;
    if (!c)
        return CHIMERA_ERR_INVALID;
    if (!out_frames)
        return frame_count ? CHIMERA_ERR_INVALID : CHIMERA_OK;
    while (done < frame_count) {
        uint32_t take;
        if (c->step_left == 0) {
            uint32_t k;
            /* one control step: the phoneme's housekeeping, the articulators and the
             * anatomy (ch_control_step), then the network's targets for the block.
             * The staging arrays are seeded with the network's current geometry first:
             * ch_tract_targets writes only the tract's nodes and the velum port, and
             * ch_block glides every node — the trachea's and lungs' fixed areas must
             * target themselves (no step), never a stale value. */
            for (k = 0; k < c->voice.n; k++) {
                c->area_t[k] = c->voice.area[k];
                c->amin_t[k] = c->voice.amin[k];
                c->dx_t[k] = c->voice.dx[k];
            }
            for (k = 0; k < c->voice.nb; k++)
                c->port_t[k] = c->voice.port_area[k];
            ch_phoneme_tick(&c->phon, &c->ctrl, c->ctrl.clock);
            if (ch_control_step(&c->ctrl, &c->tract)) {
                ch_tract_targets(&c->tract, c->area_t, c->amin_t, c->dx_t, c->port_t);
                c->blk.area_target = c->area_t;
                c->blk.amin_target = c->amin_t;
                c->blk.dx_target = c->dx_t;
                c->blk.port_area_target = c->port_t;
                c->blk.noise = c->tract.noise;
                c->blk.n_noise = c->tract.n_noise;
                c->blk.glottis = c->ctrl.glottis;
                c->blk.p_lung = c->ctrl.p_lung;
                ch_block(&c->voice, &c->blk);
            }
            c->step_left = c->voice.ctrl_every;
        }
        take = frame_count - done;
        if (take > c->step_left)
            take = c->step_left;   /* a control block is never straddled */
        ch_render(&c->voice, out_frames + done, take);
        {
            /* the non-finite watchdog: zero the caller's whole buffer and report */
            uint32_t k, z;
            for (k = 0; k < take; k++)
                if (!isfinite(out_frames[done + k])) {
                    for (z = 0; z < frame_count; z++)
                        out_frames[z] = 0.0f;
                    return CHIMERA_ERR_NONFINITE;
                }
        }
        c->step_left -= take;
        done += take;
    }
    return CHIMERA_OK;
}

/* --------------------------------------------------------------- parameters --- */

typedef struct {
    const char *name, *unit;
    float mn, mx, dflt;
} param_meta_t;

/* Ranges and defaults: the sources from ch_control.c's DEFAULT_SOURCE (glide's floor is
 * the control's own mx(R(0.002), glide)); the articulators from ch_control.c's
 * SPEC_MIN/SPEC_MAX and CH_NEUTRAL, the tip's from its rest formula (rest_tip_default
 * below). Gender/age are this engine's blend controls. */
static const param_meta_t PARAM_META[CHIMERA_PARAM_COUNT] = {
    {"gender", "", 0.0f, 1.0f, 0.0f},
    {"age", "", 0.0f, 1.0f, 0.0f},
    {"glide", "s", 0.002f, 1.0f, 0.06f},
    {"pressure", "cmH2O", 0.0f, 20.0f, 8.0f},
    {"breathiness", "", 0.0f, 1.0f, 0.15f},
    {"tension", "", 0.0f, 1.0f, 0.5f},
    {"fry", "", 0.0f, 1.0f, 0.0f},
    {"roughness", "", 0.0f, 1.0f, 0.1f},
    {"vibrato_depth", "cents", 0.0f, 300.0f, 0.0f},
    {"vibrato_rate", "Hz", 0.1f, 14.0f, 6.0f},
    {"drift", "cents", 0.0f, 100.0f, 5.0f},
    {"brightness", "", 0.0f, 1.0f, 0.25f},
    /* articulators, ch_tract.h ArticKey order */
    {"jaw", "cm", -0.1f, 2.6f, 0.6f},
    {"tongue_body_x", "cm", 1.0f, 4.8f, 2.9f},
    {"tongue_body_y", "cm", 4.8f, 9.2f, 6.85f},
    {"tongue_tip_x", "cm", 3.5f, 8.0f, 0.0f},       /* default computed (rest) */
    {"tongue_tip_y", "cm", 5.0f, 10.8f, 0.0f},      /* default computed (rest) */
    {"tongue_tip_curl", "", 0.0f, 1.0f, 0.0f},
    {"tongue_root", "", -1.0f, 1.0f, 0.0f},
    {"lip_aperture", "cm", -0.4f, 2.4f, 0.7f},
    {"lip_protrusion", "cm", -0.2f, 1.5f, 0.2f},
    {"lip_width", "", 0.0f, 1.0f, 0.5f},
    {"labiodental", "", 0.0f, 1.0f, 0.0f},
    {"velum", "cm", -0.25f, 1.4f, -0.15f},
    {"larynx", "cm", -1.6f, 1.6f, 0.0f},
    {"epilarynx", "", 0.0f, 1.0f, 0.0f},
    {"ventricular", "", 0.0f, 1.0f, 0.0f},
    {"lateral", "", 0.0f, 1.0f, 0.0f},
    {"dorsum", "", 0.0f, 1.0f, 0.0f},
};

/* ch_control.c rest_tip() at the neutral posture: the tongue tip's rest behind the
 * lower incisors, carried by the jaw (its drags from the tongue body are zero at rest) */
static void rest_tip_default(ch_real *x, ch_real *y)
{
    const ch_real cx = R(-2.5), cy = R(10.5), px = R(6.45), py = R(7.35);
    ch_real ang = -CH_NEUTRAL[CH_JAW] / R(9.84), dx = px - cx, dy = py - cy;
    *x = cx + dx * COS(ang) - dy * SIN(ang) + R(0.3) * (CH_NEUTRAL[CH_TB_X] - CH_NEUTRAL[CH_TB_X]);
    *y = cy + dx * SIN(ang) + dy * COS(ang) + R(0.35) * (CH_NEUTRAL[CH_TB_Y] - CH_NEUTRAL[CH_TB_Y]);
}

static int param_ok(int p)
{
    return p >= 0 && p < CHIMERA_PARAM_COUNT;
}

const char *chimera_parameter_name(ChimeraParameter p)
{
    return param_ok((int)p) ? PARAM_META[p].name : NULL;
}

const char *chimera_parameter_unit(ChimeraParameter p)
{
    return param_ok((int)p) ? PARAM_META[p].unit : NULL;
}

void chimera_parameter_range(ChimeraParameter p, float *min_out, float *max_out)
{
    float mn = 0.0f, mx = 0.0f;
    if (param_ok((int)p)) {
        mn = PARAM_META[p].mn;
        mx = PARAM_META[p].mx;
    }
    if (min_out)
        *min_out = mn;
    if (max_out)
        *max_out = mx;
}

float chimera_parameter_default(ChimeraParameter p)
{
    if (!param_ok((int)p))
        return 0.0f;
    if (p == CHIMERA_PARAM_TONGUE_TIP_X || p == CHIMERA_PARAM_TONGUE_TIP_Y) {
        ch_real x, y;
        rest_tip_default(&x, &y);
        return (float)(p == CHIMERA_PARAM_TONGUE_TIP_X ? x : y);
    }
    return PARAM_META[p].dflt;
}

float chimera_get_parameter(const Chimera *c, ChimeraParameter p)
{
    if (!c || !param_ok((int)p))
        return 0.0f;
    if (p == CHIMERA_PARAM_GENDER)
        return (float)c->gender;
    if (p == CHIMERA_PARAM_AGE)
        return (float)c->age;
    if (p < CHIMERA_PARAM_JAW) {
        /* the sources, in DEFAULT_SOURCE order after the two mix controls */
        const ch_real *const F[] = {
            &c->user_source.glide, &c->user_source.pressure, &c->user_source.breathiness, &c->user_source.tension,
            &c->user_source.fry, &c->user_source.roughness, &c->user_source.vibrato_depth, &c->user_source.vibrato_rate,
            &c->user_source.drift, &c->user_source.brightness};
        return (float)*F[p - CHIMERA_PARAM_GLIDE];
    }
    return (float)c->ctrl.target[p - CHIMERA_PARAM_JAW];
}

int chimera_set_parameter(Chimera *c, ChimeraParameter p, float value)
{
    float mn, mx;
    if (!c || !param_ok((int)p) || !isfinite(value))
        return CHIMERA_ERR_INVALID;
    chimera_parameter_range(p, &mn, &mx);
    if (value < mn)
        value = mn;
    else if (value > mx)
        value = mx;
    if (p == CHIMERA_PARAM_GENDER) {
        if ((double)value == c->gender)
            return CHIMERA_OK;   /* a same-value write: nothing to morph */
        c->gender = (double)value;
        apply_mix_preserve(c);
        return CHIMERA_OK;
    }
    if (p == CHIMERA_PARAM_AGE) {
        if ((double)value == c->age)
            return CHIMERA_OK;   /* a same-value write: nothing to morph */
        c->age = (double)value;
        apply_mix_preserve(c);
        return CHIMERA_OK;
    }
    if (p < CHIMERA_PARAM_JAW) {
        switch (p) {
        case CHIMERA_PARAM_GLIDE: c->user_source.glide = (ch_real)value; break;
        case CHIMERA_PARAM_PRESSURE: c->user_source.pressure = (ch_real)value; break;
        case CHIMERA_PARAM_BREATHINESS: c->user_source.breathiness = (ch_real)value; break;
        case CHIMERA_PARAM_TENSION: c->user_source.tension = (ch_real)value; break;
        case CHIMERA_PARAM_FRY: c->user_source.fry = (ch_real)value; break;
        case CHIMERA_PARAM_ROUGHNESS: c->user_source.roughness = (ch_real)value; break;
        case CHIMERA_PARAM_VIBRATO_DEPTH: c->user_source.vibrato_depth = (ch_real)value; break;
        case CHIMERA_PARAM_VIBRATO_RATE: c->user_source.vibrato_rate = (ch_real)value; break;
        case CHIMERA_PARAM_DRIFT: c->user_source.drift = (ch_real)value; break;
        case CHIMERA_PARAM_BRIGHTNESS: c->user_source.brightness = (ch_real)value; break;
        default: return CHIMERA_ERR_INVALID;
        }
        c->ctrl.source = c->user_source;
        c->ctrl.source.f0 = (ch_real)c->pitch;
        ch_control_set_source(&c->ctrl, &c->ctrl.source);
        return CHIMERA_OK;
    }
    c->ctrl.target[p - CHIMERA_PARAM_JAW] = (ch_real)value;
    return CHIMERA_OK;
}

/* -------------------------------------------------------------------- head --- */

/* every copied point and scalar finite (chimera_build_head's contract) */
static int head_points_finite(const ChimeraHead *h)
{
    const ChimeraPath *paths[] = {&h->skin, &h->airway, &h->tongue, &h->nasal, &h->skull, &h->brain, &h->sulcus,
                                  &h->upper_lip, &h->lower_lip, &h->velum, &h->palate, &h->jaw, &h->upper_teeth,
                                  &h->lower_teeth, &h->trachea[0], &h->trachea[1]};
    unsigned i;
    int q;
    for (i = 0; i < sizeof paths / sizeof paths[0]; i++)
        for (q = 0; q < paths[i]->count && q < CHIMERA_HEAD_POINTS; q++)
            if (!isfinite((double)paths[i]->points[q].x) || !isfinite((double)paths[i]->points[q].y))
                return 0;
    for (i = 0; i < (unsigned)h->vertebrae_count && i < 9; i++)
        if (!isfinite((double)h->vertebrae[i][0].x) || !isfinite((double)h->vertebrae[i][0].y)
            || !isfinite((double)h->vertebrae[i][1].x) || !isfinite((double)h->vertebrae[i][1].y))
            return 0;
    if (!isfinite((double)h->eye_center.x) || !isfinite((double)h->eye_center.y)
        || !isfinite((double)h->eye_rx) || !isfinite((double)h->eye_ry))
        return 0;
    return 1;
}

int chimera_build_head(Chimera *c, ChimeraHead *out)
{
    ch_real x[CH_NARTIC];
    const ch_profile_t *p;
    int i, k;
    if (!c || !out)
        return CHIMERA_ERR_INVALID;
    for (i = 0; i < CH_NARTIC; i++)
        x[i] = c->ctrl.x[i];
    /* the drawing tract, at the current articulation, with no slew (dt 0) */
    ch_tract_apply(&c->draw_tract, x, 0);
    ch_profile_build(&c->draw_tract, &c->profile);
    p = &c->profile;
    memset(out, 0, sizeof *out);
#define COPY_PATH(field, src_arr, n_src)                                        \
    do {                                                                        \
        int q, n = (n_src) < CHIMERA_HEAD_POINTS ? (n_src) : CHIMERA_HEAD_POINTS; \
        for (q = 0; q < n; q++) {                                               \
            out->field.points[q].x = (float)p->src_arr[q].x;                    \
            out->field.points[q].y = (float)p->src_arr[q].y;                    \
        }                                                                       \
        out->field.count = n;                                                   \
    } while (0)
    COPY_PATH(skin, skin, p->n_skin);
    COPY_PATH(airway, airway, p->n_airway);
    COPY_PATH(tongue, tongue, p->n_tongue);
    COPY_PATH(nasal, nasal, p->n_nasal);
    COPY_PATH(skull, skull, p->n_skull);
    COPY_PATH(brain, brain, p->n_brain);
    COPY_PATH(sulcus, sulcus, p->n_sulcus);
    COPY_PATH(upper_lip, upper_lip, 12);
    COPY_PATH(lower_lip, lower_lip, 12);
    COPY_PATH(velum, velum, 11);
    COPY_PATH(palate, palate, 10);
    COPY_PATH(jaw, jaw, p->n_jaw);
    COPY_PATH(upper_teeth, upper_teeth, 5);
    COPY_PATH(lower_teeth, lower_teeth, 7);
#undef COPY_PATH
    for (k = 0; k < 2; k++) {
        for (i = 0; i < 2; i++) {
            out->trachea[k].points[i].x = (float)p->trachea[k][i].x;
            out->trachea[k].points[i].y = (float)p->trachea[k][i].y;
        }
        out->trachea[k].count = 2;
    }
    out->vertebrae_count = p->n_vertebrae;
    for (i = 0; i < p->n_vertebrae && i < 9; i++) {
        out->vertebrae[i][0].x = (float)p->vertebrae[i][0].x;
        out->vertebrae[i][0].y = (float)p->vertebrae[i][0].y;
        out->vertebrae[i][1].x = (float)p->vertebrae[i][1].x;
        out->vertebrae[i][1].y = (float)p->vertebrae[i][1].y;
    }
    out->eye_center.x = (float)p->eye_c.x;
    out->eye_center.y = (float)p->eye_c.y;
    out->eye_rx = (float)p->eye_rx;
    out->eye_ry = (float)p->eye_ry;
    /* the contract: every returned point is finite; otherwise zero the output */
    if (!head_points_finite(out)) {
        memset(out, 0, sizeof *out);
        return CHIMERA_ERR_NONFINITE;
    }
    return CHIMERA_OK;
}
