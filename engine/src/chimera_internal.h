/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * INTERNAL engine layout — not part of the public API (chimera.h stays clean). Shared by
 * chimera.c and the scenario tests (the `hold` scenario inspects the gestural score and
 * the phoneme state directly to cross the hold-extension threshold without rendering it).
 */
#ifndef CHIMERA_INTERNAL_H
#define CHIMERA_INTERNAL_H

#include "chimera.h"

#include "ch_common.h"
#include "ch_phoneme.h"
#include "ch_profile.h"

struct Chimera {
    /* the imported full-physics voice and its control */
    ch_voice_t voice;
    ch_tract_t tract;         /* the audio anatomy (draw always 0) */
    ch_tract_t draw_tract;    /* chimera_build_head's own anatomy (draw always 1) */
    ch_control_t ctrl;
    ch_block_t blk;
    ch_real area_t[CH_MAXN], amin_t[CH_MAXN], dx_t[CH_MAXN], port_t[CH_MAXB];

    /* the body mix and pitch */
    double gender, age;       /* 0 male/adult .. 1 female/child */
    double pitch;             /* the effective pitch (explicit, or the body's default) */
    int pitch_explicit;
    ch_source_t user_source;  /* the caller's source settings (f0 rides with pitch) */

    /* the calibrated tables: a whole body's statics, or the blend's instance storage */
    ch_phon_tab_t tab;
    ch_phon_t phon_store[CH_PHON_N];
    ch_vowel_t vow_store[CH_VOW_N];

    /* the live phoneme */
    ch_phoneme_state_t phon;

    /* rendering */
    uint32_t step_left;       /* samples left in the current control block */

    /* chimera_build_head's working storage (no allocation at call time) */
    ch_profile_t profile;
};

#endif /* CHIMERA_INTERNAL_H */
