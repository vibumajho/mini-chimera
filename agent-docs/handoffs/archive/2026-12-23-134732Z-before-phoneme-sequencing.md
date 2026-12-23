> Archive note: archived from `agent-docs/handoffs/current.md` at
> 2026-12-23T134732Z. The snapshot below was written on 2026-12-22, immediately
> before its principal-requested local commit. Only this note and the relative-link
> depth were changed during archiving.

# Handoff: Audio Unit component, engine transitions, and shared UI

Written 2026-12-22, immediately before the principal-requested local commit.

## Repository state

- Base HEAD while writing: `1cdaea098284dd445947861b3191db6ab0b3a637`.
- The Audio Unit implementation, engine transitions, shared UI, SwiftPM package,
  build/test tooling, notices, and this handoff are uncommitted while writing
  and are intended for one local commit. No push is requested.
- The SwiftPM package root is `SwiftPackages/MiniChimera/`, with its manifest,
  sources, tests, and ignored build artifacts under that directory. Build
  recipes deliberately use SwiftPM's native build system to preserve this
  nested layout.
- Component usage and architecture: [`../../audio-unit.md`](../../audio-unit.md).
  Standalone UI architecture: [`../../desktop-poc.md`](../../desktop-poc.md).
  Tool admission: [`../../tool-ledger.md`](../../tool-ledger.md). Attribution:
  [`../../../NOTICE.md`](../../../NOTICE.md) and the folder notices it indexes.

## Implemented state

- `zig-out/au/MiniChimera.component` is a standalone AUv2 music instrument;
  there is no `.app` or `.appex`. Its identity is
  `umajho.vibumajho.mini-chimera.audio-unit`, manufacturer `vbum`, display name
  `Vibumaĵo: Mini Chimera`, and component triple `aumu nrpn vbum`. It is
  ad-hoc-signed for local use only and exports only
  `_MiniChimeraComponentFactory` at macOS 14.0 or later.
- Swift owns component properties, parameters, saved state, automation,
  rendering, and Cocoa UI. A small C shim owns only the AUv2 factory/selector
  ABI. `Scripts/build_au.py` owns canonical component metadata and validated
  bundle generation; no Xcode project is used.
- All 32 parameters, including pronunciation, its dictionary, and master gain,
  are automatable and persisted. Dictionary 76 is currently the only supported
  dictionary; other IDs are rejected rather than aliased as ARPABET. Saved
  states without a dictionary still restore as ARPABET. `PresentPreset`
  distinguishes Default from Custom truthfully.
- UI-driven edits emit parameter-specific value-change and begin/end-gesture
  events, including discrete pronunciation selections, so Logic-style
  automation recording works. Ramped automation interpolates across blocks:
  engine parameters use a 32-frame control grid and master gain is per-sample.
- Exact one-letter ARPABET NRPN is implemented for all 39 engine symbols.
  Incoming selection is not echoed; explicit UI selection emits once through
  the MIDI event-list callback. MIDI input/output uses only selector `0x0107`
  and property `63` with MIDI-1.0 UMP; no legacy packet transport remains.
- Mid-note selection now calls `chimera_transition`: old articulation releases
  into the new phoneme while pitch, amplitude, note identity, pressure, gate,
  and glottis history continue. Silent selection arms the next note. This works
  through NRPN, UI selection, and pronunciation automation.
- Body/gender/age changes preserve the active phoneme and retarget ongoing
  gestures to the new body instead of restarting it. Pressure, glottis phase,
  articulator state, and score timing survive. Full `chimera_reset` still
  performs a complete reset.
- The shared Zig/raylib UI runs in standalone and component contexts. Plugin
  controls show the actual note/bend/preview pitch and synchronize host changes
  without overwriting active edits. Multiple views work; hidden, detached,
  miniaturized, or empty-visibility views skip initialization and drawing.
- Rendering is render-thread-owned with preallocated queues and atomic head
  snapshots. The engine runs at 44.1 kHz, with deterministic host-rate
  resampling. Note handling includes velocity, last-note priority, per-channel
  bend and sustain, and panic controllers.
- Standalone behavior remains direct: `./zig-out/bin/mini-chimera` or `just run`.

## Verification snapshot

- `just test`: 14/14 engine scenarios, 1056/1056 checks, 5.07 s wall time.
  This includes continuous body morphing and 115 checks for mid-note phoneme
  transitions.
- `just test-swift`: 222/222 tests, including ramps, automation gestures,
  dictionary/state handling, mid-note transitions, resampling, and two visible
  views followed by a hidden stop check.
- `just test-component-host`: 80/80 checks through the real built component,
  including audible NRPN-selected synthesis and no MIDI echo.
- `just test-bridge`: 7/7 scenarios, 248/248 checks, 0.01 s wall time.
- Component packager: 41/41 structural-data selfchecks.
- `just au`: production build and ad-hoc signature verification passed;
  `just au-verify` passed. `just run` standalone startup and audio-stream
  initialization passed.
- No installation or system registration was performed. `auval` has not been
  run against an installed component, and an interactive Logic Pro automation
  pass remains worthwhile.

## Remaining issues for next session

- **Variadic sampling-rate engine support:** the physics network is still the
  generated 44.1 kHz topology. Native rate variation requires porting the
  dynamic airway builder and validating each supported rate; changing `fs`
  alone would be acoustically wrong. Host-rate resampling remains the correct
  current behavior.
- **Phoneme interaction beyond one-at-a-time transition:** the new transition
  API replaces the current phoneme rather than modeling an utterance or
  overlap. Vowels and consonants do not yet interact naturally as sequences.
  For example, `k` followed by `aa` should produce `ka` with consonant-to-vowel
  co-articulation, not just an independent replacement. Implement proper
  sequencing/overlap for C+C, V+V, C+V, and longer phoneme chains, including
  timing and release behavior across the chain.
- Distribution remains out of scope: the current signature and architecture
  are local-development choices, not a universal, notarized package. OpenGL is
  deprecated but currently functional. An installed `auval` run and interactive
  DAW checks are still needed before making stronger compatibility claims.
