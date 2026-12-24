# Handoff: MIDI, pronunciation catalogs, UI, and recording gaps

> Archived 2026-12-24T020416Z from `agent-docs/handoffs/current.md` before replacement.

Written 2026-12-23, at the principal's explicit request. This handoff does not create a commit.

## Repository state

- HEAD while writing: `b22e82fb4eadcab05d153affd9bd445b6f5d43fa`.
- All implementation and documentation changes described below are **uncommitted**. No commit was
  created for this handoff.
- Pre-existing staged changes to `.gitmodules` and `vendor/chimera-vocal-synth` are unrelated user
  work. They must remain staged and excluded from any agent-created commit.
- Previous snapshot:
  [`2026-12-23-184335Z-before-midi-ui-handoff.md`](2026-12-23-184335Z-before-midi-ui-handoff.md).
- Canonical architecture and protocol references: [`../../audio-unit.md`](../../audio-unit.md),
  [`../../desktop-poc.md`](../../desktop-poc.md), and
  [`../../pronunciation-protocol.md`](../../pronunciation-protocol.md). Tool admission:
  [`../../tool-ledger.md`](../../tool-ledger.md).

## Implemented state

- The engine and Swift catalogs contain all 99 simple/component and composite phonemes. Every AU
  index maps losslessly to a canonical IPA-number ID; unnumbered diphthongs use -1...-5, `ɝ` -6,
  and affricates -101...-109. AU labels are `IPA (X-SAMPA)`; the shared UI uses X-SAMPA without a
  new font and offers IPA and ARPAbet dictionaries above manner categories.
- NRPN uses CC6 for the dictionary and CC38 for its 7-bit value. IPA dictionary 73 carries canonical
  indices 0...98; ARPAbet dictionary 76 retains the original one-letter mapping. CC6 persists across
  repeated CC38, RPN Null only deselects, and the signed-14-bit experiment is removed.
- The standalone has an opt-in virtual-MIDI destination with process-unique names, MIDI note/CC/NRPN
  input, per-channel state, and explicit preview/MIDI ownership arbitration. It currently has no
  corresponding MIDI-output source.
- The AU dictionary parameter/state is removed, saved state is version 2, and
  `kAudioUnitProperty_SupportsMPE` explicitly returns read-only zero so Logic Pro does not replace
  pronunciation labels with its MIDI Mono Mode menu.
- Final UI layout: left column is head, X/Y pad, pitch, then pronunciation/speak; the right column
  places tabs/sliders first, deliberate space, then VIRTUAL MIDI. In the AU the MIDI controls are
  hidden. Popup-overlap input masks and actual-state MIDI toggling are implemented.

## Verification snapshot

- `just build` and `just au` passed, including 41/41 packager self-checks and ad-hoc signature
  verification.
- `just test`: **17/17 scenarios, 3882/3882 checks**, 4.78 s wall time. `catalog99` has 1489 checks
  and `play99` has 1207 checks; all scenarios remain below the 20 s ceiling.
- `just test-virtual-midi`: **11/11 scenarios, 203/203 checks**, 0.01 s wall time.
- `just test-swift`: **221/221 tests passed**.
- `just test-component-host`: **87/87 checks passed**, including both dictionary paths.
- `just test-bridge`: **7/7 scenarios, 248/248 checks**.
- `just au-verify`: bundle structure and ad-hoc signature passed.
- `git diff --check` and local documentation-link checks passed.
- These checks do not exercise Logic Pro's interactive recording/automation UI; the two bugs below
  remain present.

## Outstanding bugs confirmed by the principal

1. **Standalone parameter automation cannot be recorded by Logic Pro.** Touch automation works for
   AU parameters, but the standalone virtual device produces no corresponding updates. This is an
   implementation oversight, not intended behavior: the standalone currently has no MIDI-output
   source and no defined parameter-automation output mapping. A fix needs an explicit output path
   and mapping; arbitrary CC assignments must not be invented silently.
2. **Preview notes are not recorded in either host, including microtonal pitch.** Clicking the
   pronunciation/speak button only drives the engine's preview. The AU emits pronunciation NRPN but
   does not emit preview note-on/off, and the standalone has no output endpoint at all. Preview
   recording needs note-on/off output with correct cancellation/cleanup and pitch bend representing
   the exact microtonal frequency. These fixes are **not implemented** in this handoff.

## Boundaries

- No interactive listening, DAW recording test, component installation, system registration, or
  installed `auval` run was performed.
- The human-maintained root `README.md` was not edited. Its original ARPAbet exchange remains valid;
  the added IPA dictionary is documented in
  [`../../pronunciation-protocol.md`](../../pronunciation-protocol.md).
- No `x-smart` agent was used for the latest work, and no subagent was used for this handoff.
