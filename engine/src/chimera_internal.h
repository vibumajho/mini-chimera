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

    /* the pitch */
    double pitch;             /* the effective pitch (explicit, or the male body's default) */
    int pitch_explicit;
    ch_source_t user_source;  /* the caller's source settings (f0 rides with pitch) */

    /* the calibrated tables (the fixed male body's set, passed to the phoneme layer) */
    ch_phon_tab_t tab;

    /* the live phoneme */
    ch_phoneme_state_t phon;

    /* rendering */
    uint32_t step_left;       /* samples left in the current control block */

    /* chimera_build_head's working storage (no allocation at call time) */
    ch_profile_t profile;
};

#endif /* CHIMERA_INTERNAL_H */
