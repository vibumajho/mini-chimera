# Handoff: MIDI recording works, AU first-selection replay gap

> Archived 2026-12-25T213648Z from `agent-docs/handoffs/current.md` before the fixed-Male handoff.

Written 2026-12-24, at the principal's explicit request, before the requested commit. This handoff
records an outstanding AU replay bug; it does not diagnose or fix that bug.

## Repository state

- HEAD while writing: `c1ab0d00ccce79ee57514ebb81dd196534eb116a`.
- All implementation and documentation changes described below are **uncommitted** at the time of
  writing. The principal explicitly requested a commit after this handoff.
- Previous snapshot:
  [`2026-12-24-020416Z-before-au-replay-handoff.md`](2026-12-24-020416Z-before-au-replay-handoff.md).
- Canonical architecture and protocol references: [`../../audio-unit.md`](../../audio-unit.md),
  [`../../desktop-poc.md`](../../desktop-poc.md), [`../../midi-output.md`](../../midi-output.md), and
  [`../../pronunciation-protocol.md`](../../pronunciation-protocol.md).
- Principal-decision rule for identities, names, and codes/numbers:
  [`../../agent-rules-generic.md`](../../agent-rules-generic.md).

## Implemented state

- **Standalone + Virtual MIDI:** the standalone publishes a process-unique CoreMIDI destination and
  source. UI-originated engine-parameter changes emit the approved dedicated CC mapping and decode
  it on input without echo. Preview output includes pronunciation snapshots and note-on/off with
  microtonal pitch bend, timed so Logic preserves the phoneme and bend-before-note ordering. Preview
  echo suppression prevents returned output from killing the held voice, and ordinary piano-roll
  input and later recorded playback still work. The principal confirmed that the Virtual MIDI replay
  bug is fixed.
- **Audio Unit:** property 47 advertises one MIDI output and property 63 emits MIDI-1.0 UMP event
  lists; host protocol properties accept MIDI 1.0 and 2.0. The unsuccessful legacy packet-list
  fallback was removed. Preview output includes pronunciation snapshots, note-on/off, microtonal
  bend, bounded transport, refusal retries, and cancellation cleanup. Logic Pro's receiving-track
  **Internal MIDI In → Instrument Output** route records AU notes and pronunciation changes. AU
  parameter automation remains native and independent of MIDI routing.
- **Protocol:** IPA uses dictionary 127 with shifted payloads `1...99`; CC38=0 is unused and never
  selects AA. ARPAbet dictionary 76 retains its original one-letter bytes. Explicit Pitch Bend
  Sensitivity messages and NULL-first transactions were removed. The native AU pronunciation
  parameter retains its original `0...98` range and 99 `IPA (X-SAMPA)` labels.
- The native UI, catalog of 99 phonemes, parameter automation gestures, saved-state version 2, and
  explicit non-MPE metadata remain intact.

## Verification snapshot

- `just au`: passed, including **41/41 packager self-checks** and ad-hoc signature verification.
- `just au-verify`: bundle structure and ad-hoc signature passed.
- `just test-swift`: **257/257 tests passed**, 2.42 s wall time.
- `just test-component-host`: **94/94 checks passed**, 0.34 s scenario time.
- `just test-virtual-midi`: **22/22 scenarios, 535/535 checks**, 0.03 s runner wall time, plus
  **100/100 real-engine integration checks**, covering ordinary audible notes, preview echo
  suppression, initial-phoneme replay, and timed preview phases; 0.62 s combined wall time.
- `just test`: **17/17 scenarios, 3882/3882 checks**, 4.80 s wall time. Every scenario remained
  below the 20 s ceiling.
- `just test-bridge`: **7/7 scenarios, 248/248 checks**, 0.02 s wall time.
- Documentation-link checks and `git diff --check` passed.

## Outstanding bug confirmed by the principal

**AU replay loses the first A of a repeated selection sequence.** With the recording
`A → A → B → B → C → C`, replay from initial pronunciation `D` produces
`D → A → B → B → C → C`, not the expected `A → A → B → B → C → C`. AU note recording itself works.
The first A is not applied, while the second A and later selections are applied. The cause is not
diagnosed in this handoff, and no further fix was attempted before the requested commit.

The standalone's superficially similar initial-pronunciation replay bug is fixed; this outstanding
bug is specific to the AU.

## Diagnostic oversight and correction

- For the oversight in the repeated Pitch Bend Sensitivity RPN proposal itself—not only the later
  causal claim—see the canonical correction in
  [`../../midi-output.md`](../../midi-output.md#design-correction-repeated-pitch-bend-sensitivity-rpn).
- Earlier analysis claimed that Logic Pro coalesced simultaneous CC6 values and thereby discarded the
  pronunciation dictionary. **That claim was unsupported and is withdrawn.** No authoritative
  evidence was found that Logic Pro behaves this way. The AU replay cause remains undiagnosed.
- The MIDI Association's
  [Control Change table](https://midi.org/midi-1-0-control-change-messages) confirms that RPN and
  NRPN Data Entry share CC6/CC38 and are order-sensitive. It does not establish Logic-specific
  coalescing. [JUCE issue #943](https://github.com/juce-framework/JUCE/issues/943) documents similar
  behavior in JUCE, not Logic Pro. Apple's
  [Smart Quantize documentation](https://support.apple.com/guide/logicpro/midi-quantization-types-lgcpbc6a2df2/mac)
  says MIDI events retain their original order.
- The oversight was presenting a plausible mechanism as fact before proving it through an actual
  host-level reproduction. Future diagnosis must distinguish recorded evidence from hypotheses and
  must not infer a host implementation from a protocol conflict alone.

## Boundaries

- No installed `auval`, component installation, system registration, or commit had been performed
  when this handoff was written. The principal's interactive tests confirmed AU recording and the
  outstanding replay sequence above.
- The human-maintained root `README.md` was not edited. Its original ARPAbet exchange remains valid;
  IPA dictionary 127 is documented in [`../../pronunciation-protocol.md`](../../pronunciation-protocol.md).
- No `x-smart` agent was used for the latest work. This handoff was written directly by the main
  agent, not delegated.
