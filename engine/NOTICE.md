# Notices for `engine/`

This folder combines this repository's own engine code with imported MIT-licensed code
from third parties. Each imported file keeps its original SPDX/copyright header; files
that were modified after import carry a `PORT MODIFICATION` note in their header. This
notice is self-contained: it records everything third-party in this folder.

## Upstream projects

- **CHIMERA** — the Chimera Vocal Synth by **Jameson Hodge**
  (https://github.com/jamesondh/chimera-vocal-synth), MIT licensed.
- **fm-1-chimera-vocal** — “A FM-1 port of the Chimera Vocal Synth” by **Shan-Sherif**
  (https://github.com/shan-sherif/fm-1-chimera-vocal), the C port this engine imports
  from. The port of CHIMERA's voice and anatomy to C, and the generated headers derived
  from CHIMERA's calibrated data, are by Shan-Sherif; CHIMERA itself is by Jameson Hodge.

- Source: `vendor/fm-1-chimera-vocal` submodule, pinned at commit
  **482e18add3e94443bc18b3731ff6105518549543** (referenced by the importer as v1.2.0).
- License: **MIT**. The exact license text is in
  [`LICENSES/MIT-CHIMERA.txt`](LICENSES/MIT-CHIMERA.txt) (copied verbatim from the
  upstream repository's `LICENSES/MIT-CHIMERA.txt`).
- Security audit note (per `AGENTS.md`): FM-1 CFW ecosystem projects are never exempt
  from audit; the imported files were read in full before use, and contain no IO, no
  network, no file, no clock and no host access — pure computation over their inputs.
  No optional include remains: after this port's cleanup (below) the firmware-side
  MPL-2.0 `fastmath.h` include is gone entirely and every build path uses only
  `<math.h>` (plus `<stdint.h>`/`<string.h>`).

## Imported files (all MIT, per the headers)

| This folder                        | Imported from (fm-1-chimera-vocal) | Changes after import |
| ---------------------------------- | ---------------------------------- | -------------------- |
| `src/ch_common.h`                  | `engine/ch_common.h`               | modified (see below) |
| `src/ch_voice.h`                   | `engine/ch_voice.h`                | modified (see below) |
| `src/ch_voice.c`                   | `engine/ch_voice.c`                | none                 |
| `src/ch_tract.h`                   | `engine/ch_tract.h`                | modified (see below) |
| `src/ch_tract.c`                   | `engine/ch_tract.c`                | modified (see below) |
| `src/ch_control.h`                 | `engine/ch_control.h`              | none                 |
| `src/ch_control.c`                 | `engine/ch_control.c`              | none                 |
| `src/ch_profile.h`                 | `engine/ch_profile.h`              | none                 |
| `src/ch_profile.c`                 | `engine/ch_profile.c`              | none                 |
| `src/ch_phon_data.h`               | `engine/ch_phon_data.h`            | none                 |
| `src/voice_male.h`                 | `app/dsp/voice_male.h`             | none (renamed)       |
| `src/voice_bodies.h`               | `app/dsp/voice_bodies.h`           | none (renamed)       |

`ch_phon_data.h` is generated from CHIMERA's calibrated phoneme/vowel data
(`lab phonemes`) and carries “do not edit”; it is imported unmodified.
`voice_male.h`/`voice_bodies.h` are generated headers (`lab/tools/gen_voice_header.py`,
`lab/tools/gen_bodies_header.py`) and are imported unmodified, only renamed into
`engine/src/`.

`engine/ch_speech.c`/`ch_speech.h` are MIT but were **not** imported whole: only their
phoneme-level parts (the table types, the calibrated tables' access, ARPAbet/IPA
resolution, diphthong expansion, the gesture atoms) were extracted into this folder's
own `src/ch_phoneme.h`/`src/ch_phoneme.c`, with source citations per section. Not
imported at all, per this project's scope decisions: CMUdict data (`ch_dict_data.h`),
text/G2P, Klatt durations, word/syllable/utterance and song planning, the beatbox
(`ch_beat.*`), live mode (`ch_live.*`), the waveguide (`ch_wave.*`), the fast path
(`ch_fast.c`), and the creature/bird voice (`ch_creature.*`, `ch_syrinx_waves.h`).

## Port modifications (this repository's own edits to imported files)

- `src/ch_voice.h`
  - `ch_real` defaults to **double** (was float unless `-DCH_DOUBLE`); define `CH_FLOAT`
    explicitly for single precision. Never build with `-ffast-math`.
  - `ch_fast.c`-only material removed: `ch_fbr_t`/`ch_fnd_t`, the `fb[]`/`fn[]` staging
    arrays, the dynamic-geometry lists, the derived radiator coefficients, and the
    `ch_fast_*` entry points.
- `src/ch_common.h`
  - The `CH_FASTMATH` hand-rolled `sqrt`/`cos` substitutes removed; libm is always used,
    never fast-math.
  - The FM-1 firmware branches removed entirely: the `CH_FM1` include of fm1-base's
    MPL-2.0 `fastmath.h` and every `fm_*` approximate maths helper, the
    `CH_FREESTANDING` declarations, the `.c1_text` RAM-section attributes (`CH_IN_RAM`,
    `CH_RAM`, `CH_HOT`) and the `CH_FAR` long-call plumbing. Desktop builds use
    `<math.h>` only; the portable `CH_FLOAT` (libm `f` variants) vs default-double paths
    remain.
- `src/ch_tract.h` / `src/ch_tract.c`
  - The waveguide-only `ch_shape_t` snapshot and `ch_tract_shape()` removed (this engine
    feeds only the full-physics path, `ch_tract_targets()`).
  - The `CH_IN_RAM` placement attributes and the `CH_FAR(fn)(...)` call sites removed —
    the inner-loop helpers (`ray_line`, `ray_polyline`, `ray_crossings`, `project_on`,
    `signed_gap`) are called directly. The inert lab instrumentation (`CH_COUNT`,
    `CH_ANALYZE`'s `CH_PART`) stays.

Everything else in `src/` (`chimera.c`, `ch_phoneme.h/.c`, `chimera_internal.h`) and
`include/chimera.h` is this repository's own code, MIT licensed, and is a new
wrapper/adaptation over the imported files; `src/ch_phoneme.c` additionally carries
extracted, cited portions of the upstream `engine/ch_speech.c` (same MIT license and
authors as above). On top of the imported files, this port's body-change paths scale
only the glottis port with the body (`port_len = 0.3·k`, `port_slit = 1.4·k`,
CHIMERA's functional relations); every other network constant stays the shared male
one. `apply_mix_reset` (chimera_create and `chimera_reset`) reconstructs the shared
male full-physics topology and re-lands it on the neutral shape; the body/mix change
paths (`apply_mix_preserve`) morph in place instead — the calibrated tables, the
anatomy's landmarks, the glottis port scaling and the control's body scale and source
pitch are re-derived while the network's pressures/flows/wall state and glottis phase,
the control's clock/score/articulators/gate/pitch glide and the live phoneme (its
table rows re-pointed by IPA via `ch_phoneme_retarget`) all continue, so a sounding
phoneme never stops on a body change and a same-value write changes nothing.

One further port-level addition to the live-hold model: `chimera_transition` /
`ch_phoneme_transition` hand a sounding phoneme over to a new one mid-note with
co-articulation — the open tag's gestures ramp out at the current score clock
(`ch_score_release`), the voice gate is untouched, and a fresh tag installs the new
phoneme's rows, gestures and hold span as `ch_phoneme_start` would, so pitch,
pressure, glottis phase, articulator motion and the audio continue through the
handover. On top of that, the outgoing stop/affricate plays its release at the
handover under its own tag, before the install, at every live boundary — into an
open-airflow phoneme or into another closure alike. This is an upstream adaptation,
not a literal import: the original planner always schedules an affricate's release
(independent of the next segment) and FM-1's live path gives a voiceless stop the
unaspirated short burst whenever the next segment is not a vowel. A voiceless stop
aspirates fully only when the incoming phoneme is a vowel and the OUTGOING stop was
not itself immediately preceded by "s" in the same continuous note — the one-bit
history describes the stop's own predecessor (s→k→vowel de-aspirates the k), never
the incoming vowel's; every other stop boundary takes the short unaspirated release,
voiced stops use their short release and affricates their fricative release exactly
as on stop. That one-bit "previous phoneme" history is
only the immediate-neighbour fallback of FM-1's live path — not the original
planner's broader word/onset/stress logic — and exists only within continuous play:
it is cleared by start, stop, a tap's expiry during rendering, a handover from an
already-finished tap (which hands over with no release behaviour) and by reset, and a
body morph leaves it alone.
CHIMERA's planner (and this port's `chimera_start`, which stops and releases the
previous phoneme) has no equivalent for the mid-note handover itself; this is new
code, not an upstream behaviour.

`../LICENSE` (the repository root) is human-maintained and is not altered by agents.
