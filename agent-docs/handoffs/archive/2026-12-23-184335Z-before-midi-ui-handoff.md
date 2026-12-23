# Handoff: Online phoneme sequencing and lifecycle-safe context

> Archived from `agent-docs/handoffs/current.md` on 2026-12-23T18:43:35Z.


Written 2026-12-23, immediately before the principal-requested local commit.

## Repository state

- Base HEAD while writing: `a8934fe14f0fdd7505084390352e218a02250098`.
- The engine sequencing changes, the design page, this handoff, and the archived previous
  handoff are uncommitted while writing and are intended for one local, path-scoped commit.
- Pre-existing staged changes to `.gitmodules` and `vendor/chimera-vocal-synth` are unrelated
  user work. They are deliberately excluded from that commit and must remain staged.
- Previous snapshot:
  [`archive/2026-12-23-134732Z-before-phoneme-sequencing.md`](./2026-12-23-134732Z-before-phoneme-sequencing.md).
- Component architecture: [`../audio-unit.md`](../../audio-unit.md). Standalone architecture:
  [`../desktop-poc.md`](../../desktop-poc.md). Tool admission:
  [`../tool-ledger.md`](../../tool-ledger.md). Attribution: [`../../NOTICE.md`](../../../NOTICE.md)
  and the folder notices it indexes.

## Implemented state

- Online stop/affricate boundary articulation is implemented entirely in the engine. The
  design, upstream evidence, lifecycle rules, and explicit non-goals are canonical in
  [`../phoneme-sequencing.md`](../../phoneme-sequencing.md).
- The only sequence context is one bit recording whether the current phoneme's immediate
  predecessor in a live chain was `/s/`. Fresh starts, stops, resets, and tap discontinuities
  clear it; continuous body morphs preserve it. The engine does not infer transport jumps or
  wall-clock discontinuities.
- No plugin source, public API, parameter, manifest, build recipe, or dependency changed.
  `engine/src/chimera.c` and `engine/include/chimera.h` changed comments/contracts only.
- Runtime changes are in `engine/src/ch_phoneme.c` and its internal state in
  `engine/src/ch_phoneme.h`. Imported-source attribution is updated in `engine/NOTICE.md`.
- Reproduction and regression coverage is the `phoneme_sequencing` scenario in
  `engine/tests/test_engine.c`; the pre-existing scenarios and Swift sources were not edited.

## Verification snapshot

- `just test`: **15/15 scenarios, 1186/1186 checks, 4.75 s wall time**. The new
  `phoneme_sequencing` scenario passed **130/130 checks in 2.63 s**. Every scenario remained
  below the runner's 20 s timeout.
- `just build`: passed.
- `just test-swift`: **222/222 tests passed**. The output contains the pre-existing Swift
  test-code and OpenGL deprecation warnings; no plugin source was changed.
- `git diff --check`: passed.
- Changed-document validation: 21 local links across four Markdown files passed, and the
  archive fidelity check confirmed that only the archive note and link depth changed. A
  broader agent-docs/skills scan found one pre-existing broken link to
  `.agents/skills/generic-third-party-code.md`; it exists at the base HEAD and is outside
  this commit's scope.
- Independent upstream and final-diff reviews found no remaining functional regression. Their
  wording, tap-expiry, and test-coverage findings were addressed before the final runs.
- A parallel engine/Swift run took 5.62 s because it overlapped the Swift build; the reported
  4.75 s result is the final uncontended engine run.
- No interactive listening or DAW transport test was performed.

## Remaining issues and boundaries

- This is causal online sequencing, not the complete future-dependent CHIMERA planner. Exact
  inter-vowel timing, Klatt durations, cluster fitting, deeper pre-placement, and whole-
  syllable diphthong scheduling remain outside its scope.
- A fresh `chimera_start` is the explicit discontinuity boundary. No plugin-side transport
  relocation detector was added, and repeated identical plugin selections retain their
  existing idempotent behavior.
- The physics remains the generated 44.1 kHz topology with deterministic host-rate resampling;
  native variadic-rate topology support is still future work.
- AU packaging remains a local-development configuration. No installation, system registration,
  installed `auval` run, notarization, or distribution work was done.
