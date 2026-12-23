# Online phoneme interaction and sequencing

## Purpose

This page records the design rationale for the engine's online phoneme handovers. The
normative C API contract remains with [`chimera_transition`](../engine/include/chimera.h);
the implementation contract and state layout remain with
[`ch_phoneme.h`](../engine/src/ch_phoneme.h). Current verification snapshots belong to the
handoff, not this design page.

The goals were to make phoneme chains articulate their boundaries without changing the
plugin, adding parameters, resetting a sounding voice, or guessing about discontinuous
history. Incoming phonemes keep their natural transition ramps; there is no artificial
delay queue.

## Why the upstream planner is not a drop-in replacement

Both upstream implementations already solve sequencing, but over complete timed segment
arrays:

- FM-1's `ch_plan_utterance()` computes segment spans, overlaps vowel gestures beneath
  consonants, and schedules consonant phonation and releases. See
  [`engine/ch_speech.c`](../vendor/fm-1-chimera-vocal/engine/ch_speech.c), especially the
  planner at lines 972–1169.
- CHIMERA's live singer plans a whole syllable at note-on: an optional previous coda, the
  new onset, and the held nucleus. See
  [`phonetics/sing.rs`](../vendor/chimera-vocal-synth/crates/chimera/src/phonetics/sing.rs),
  lines 580–622, and FM-1's [`ch_live.c`](../vendor/fm-1-chimera-vocal/engine/ch_live.c),
  lines 72–99 and 144–190.

This project instead receives isolated symbols at their handover times. It does not know
the next symbol or a future vowel's timing. Exact Öhman ramp sizing, Klatt durations,
cluster fitting, and other lookahead-dependent planning therefore cannot be reproduced
faithfully by buffering nothing and guessing nothing. The implementation is a causal
online adaptation, not an import of the utterance planner.

## The online model

### Continuous play is an explicit lifecycle

Context exists only in an unbroken chain of live engine transitions:

| Event | Lifecycle action |
| --- | --- |
| Fresh `chimera_start` | Starts a new chain; any previous phoneme closes with the existing retrigger release, and sequence history is cleared. |
| Live `chimera_transition` | Continues the chain. The outgoing boundary is articulated before the new phoneme is installed. |
| `chimera_stop` | Ends the chain with the pre-existing full note-off release and clears history. |
| Tap expiry | Ends continuous history at the expiry tick. A later dead-tap handover is also treated as a lifecycle break. |
| `chimera_reset` | Clears the complete engine state, including history. |
| Body or mix morph | Preserves the chain and its context; it is not a discontinuity. |
| Invalid symbol | Changes nothing, including history. |

The engine does not inspect wall-clock gaps or transport positions. A caller must use a
fresh start for a new or discontinuous note; the engine does not infer that two transition
events were adjacent merely because they arrived in that order. No plugin-side transport
tracking was added.

### Boundary articulation

An outgoing stop or affricate releases under its **old gesture tag**, after the old tag is
released and before the new phoneme is installed. This preserves tag arithmetic, release
tails, hold extension, body retargeting, and the continuous audio state.

| Outgoing phoneme | Incoming context | Boundary behavior |
| --- | --- | --- |
| Voiceless stop | Vowel, and the stop itself was not immediately preceded by `/s/` | Full aspirated release. |
| Voiceless stop | Any consonant, or a vowel when the stop itself followed `/s/` | Short unaspirated release. |
| Voiced stop | Any | The port's existing short release. |
| Affricate | Any | Its intrinsic fricative release. |
| Any other phoneme | Any | The existing gesture handover only; no additional release gesture. |

Thus `s → k → vowel` de-aspirates the **k**: the history describes the outgoing stop's own
predecessor, never the incoming vowel's predecessor. This is the FM-1/immediate-neighbor
fallback rule, not CHIMERA's broader English word/onset/stress analysis. Note-off behavior
is unchanged and retains the full voiceless-stop aspiration.

### One bit of history, no borrowed history rows

The only sequence history is `previous_was_s`. It says that the phoneme immediately before
the current one in the live chain was IPA `s`. Each live transition reads the old value for
the outgoing release, then derives the next value from the outgoing phoneme.

There are no previous-phoneme pointers, vowel caches, deep cluster histories, timestamps,
or transport snapshots. Consequently body morphing needs no history-row retargeting, and
lifecycle clearing cannot leave stale borrowed rows behind.

### Timing and coarticulation

The old and new gestures overlap through their existing ramps and articulator latency
compensation. Vowel-to-vowel and vowel-to-consonant handovers keep their previous behavior.
Stop and affricate releases add the missing boundary phonation without delaying the new
phoneme or touching pitch, gate, pressure, glottis phase, or articulator state.

Future-dependent behavior remains intentionally absent: exact inter-vowel ramp sizing,
Klatt timing, consonant-cluster fitting, pre-placement requiring two predecessors, and
whole-syllable diphthong scheduling. Repeated-symbol policy in the plugin is also unchanged;
the engine's behavior is defined for each direct transition it actually receives.

## Implementation and verification map

- Boundary policy and lifecycle: [`ch_phoneme.c`](../engine/src/ch_phoneme.c).
- Internal state and contracts: [`ch_phoneme.h`](../engine/src/ch_phoneme.h).
- Public contract: [`chimera.h`](../engine/include/chimera.h).
- Imported-source attribution and adaptation note: [`engine/NOTICE.md`](../engine/NOTICE.md).
- Reproduction and regression scenarios: `phoneme_sequencing` in
  [`test_engine.c`](../engine/tests/test_engine.c). The scenario checks gesture ownership and
  timing for stop/vowel, `/s/` suppression, stop/stop, affricate/vowel and affricate/closure,
  invalid input, fresh starts, body morphs, tap expiry, and bounded rapid chains.

Subjective listening and interactive DAW transport tests are separate validation activities;
they are not claimed by the gesture-level and render-level checks.
