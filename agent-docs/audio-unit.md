# Audio Unit component

## Build and run

Build the standalone AUv2 component without Xcode or an app container:

```sh
just au
```

The generated, ad-hoc-signed bundle is `zig-out/au/MiniChimera.component`.
`just au` does not install or register it. `just au-verify` checks the generated
bundle and signature. After a manual installation into the user's Components
folder, `just au-validate` runs `auval` against that installed copy. The bundle
identity, component metadata, and factory name are owned by
`Scripts/build_au.py`; there is no `.app`, `.appex`, or launcher target.

The standalone UI remains independent and runs directly:

```sh
./zig-out/bin/mini-chimera
```

## Architecture

- SwiftPM (package root `SwiftPackages/MiniChimera/`) emits one dynamic library.
  `SwiftPackages/MiniChimera/Sources/ChimeraComponent/` contains only
  the small AUv2 factory and selector ABI shim. `SwiftPackages/MiniChimera/Sources/MiniChimeraAU/` owns
  the Swift component, properties, parameter metadata, saved state, MIDI
  transport, and Cocoa view factory.
- `SwiftPackages/MiniChimera/Sources/ChimeraAudio/` owns the fixed-rate render engine. Only the render
  thread calls an instance of the C synthesizer. UI and host control paths use
  preallocated event queues, atomic mirrors, and head snapshots.
- The engine renders at 44.1 kHz. The direct path is sample-exact; other host
  rates use persistent streaming linear resampling. Output is stereo,
  non-interleaved Float32. Resampling adds at most about two engine samples of
  lookahead; direct 44.1 kHz rendering adds none.
- The component exposes every synthesis parameter plus pronunciation and
  master gain (31 total). IDs and defaults come from
  `MiniChimeraParameterCatalog`. Pronunciation is indexed over all 99 catalog
  entries and its native labels are `IPA (X-SAMPA)`. There is no pronunciation
  dictionary parameter or mirror slot. `kAudioUnitProperty_SupportsMPE` is
  explicitly read-only zero, so hosts do not replace the pronunciation labels
  with their MIDI Mono Mode menu; parameter placement is not used as a
  workaround. Full-state format version 2 validates the entire patch before
  applying it and keeps notes, pedals, preview state, and resampler phase out
  of saved state. Version 1 states are rejected; no backward-compatibility
  path or dictionary state remains.
- UI edits emit parameter-specific AU value-change and begin/end-gesture events,
  including discrete pronunciation selections. Pronunciation is indexed and does
  not advertise ramping; finite host automation values clamp and round to the
  nearest catalog row, while legacy pronunciation ramps stay stepped and apply
  their quantized target at the end. Continuous-parameter ramps interpolate
  across blocks; engine parameters use a 32-frame control grid and master gain
  is per-sample. `PresentPreset` reports Default only when the patch actually
  matches it, and Custom otherwise. The pitch display follows the actual note,
  bend, or preview pitch. Gender/age retain their stable parameter addresses and
  `0...1` metadata, but all producer and restored-state paths normalize them to
  zero for the fixed-Male engine. Their inert commands do not disturb an active
  phoneme or clear audio history.
- `gui/src/ui.zig` is shared by standalone and component contexts. The AppKit
  host uses per-view OpenGL contexts in one shared object group, per-view
  input/renderer snapshots, and lazy initialization. Hidden, detached,
  miniaturized, or empty-visibility views do not initialize or draw. Hiding a
  view cancels only its local preview; host MIDI and audio continue. Multiple
  visible views are supported without retargeting a context between windows.

## MIDI and pronunciation

The implemented wire protocol and its canonical 99-entry catalog are described
in [`pronunciation-protocol.md`](pronunciation-protocol.md). The Swift encoder
and decoder are in
`SwiftPackages/MiniChimera/Sources/ChimeraCore/NRPN.swift`; the mirrored IPA,
X-SAMPA, ARPAbet, and signed-ID labels are in
`SwiftPackages/MiniChimera/Sources/ChimeraCore/Pronunciation.swift`. The AU's
former dictionary parameter, dictionary mirror, and old one-letter exchange
have been removed.

Incoming NRPN changes pronunciation without being echoed. A selection made while
a voice sounds transitions its articulation to the new phoneme at the event's
sample offset while preserving pitch, amplitude, and note state; a silent
selection arms the next voice start. Explicit UI selection emits the complete
transaction once through the host's MIDI-output callback and records a discrete
automation gesture. Preview note-on/off, microtonal bend updates, and
cancellation cleanup also use that output; their
wire contract is specified in [`midi-output.md`](midi-output.md). MIDI transport
is deliberately event-list-only: input selector `0x0107` and output property
`63`, using MIDI-1.0 UMP. Property `47` advertises the output stream, and host
protocol properties accept MIDI 1.0 or 2.0 while the AU continues to emit MIDI
1.0 for host-side conversion. Note handling includes last-note priority, retrigger/resume, velocity level,
per-channel pitch bend and sustain, and panic controllers. UI preview retains
the sequenced-note stack and never opens an audio device in the component.

## Verification snapshot

- `just build` and `just au` passed. No interactive startup, listening test, or
  Logic Pro recording/playback test was performed in this round.
- `just test`: 16/16 engine scenarios, 3756/3756 checks, 4.74 s wall time.
  The exhaustive `catalog99` scenario took 0.01 s and `play99` took 3.74 s;
  the slowest scenario was `determinism` at 4.72 s, and every scenario stayed
  below the runner's 20 s timeout.
- `just test-virtual-midi`: 22/22 standalone protocol/parser/queue/voicing,
  parameter-CC, pronunciation-output, and preview-output scenarios, 535/535
  checks in 0.03 s, plus 100/100 real-engine integration checks covering audible
  ordinary notes, preview echo suppression, initial-phoneme replay, and timed
  preview phases. The combined recipe took 2.60 s wall time, including its build.
- `just test-bridge`: 7/7 bridge scenarios, 248/248 checks, including
  concurrent queue and snapshot checks, 0.03 s runner wall time.
- `zig build test-ui-gesture`: 16/16 checks prove mouse-down begins before the
  first value, one slider engagement stays in one bracket through release, and
  cancellation/re-bracketing remains paired. The binary takes about 0.006 s.
- `just test-swift`: 275/275 tests, including dictionary-based NRPN,
  all-99-row C/Swift canonical-ID and wire-value checks, dictionary removal,
  explicit non-MPE metadata, version-2 state, fixed-Male normalization across
  producer and restored-state paths, resampling, continuous and stepped
  automation, consistent fractional-pronunciation quantization, parameter
  gestures, mid-note phoneme transitions, component callbacks, event-list MIDI,
  preview-note conversion and cleanup, transport refusal recovery, host protocol
  negotiation, AU text input, and two continuously rendering per-view OpenGL
  contexts followed by first-view teardown and a hidden stop check. The final
  parallel validation took 2.87 s wall time. The
  SwiftPM package root is `SwiftPackages/MiniChimera/` (`swift test --package-path
  SwiftPackages/MiniChimera`, native build system — the toolchain's default
  swiftbuild system would hoist the manifest to a workspace root and build
  there instead).
- `just test-component-host`: 94/94 checks through the real built component and
  Core Audio APIs, including IPA and ARPAbet dictionary NRPN input, audible
  notes, no MIDI echo, version-2 state restore, host protocol negotiation,
  and Cocoa UI discovery. The host scenario took 0.31 s. No installation was needed.
- A temporary CoreMIDI smoke executable created the standalone destination and
  source, sent note-on/off through the source, and disposed them successfully
  in 0.34 s. It was built outside the repository and required no MIDI hardware.
- `just au`: production component build and ad-hoc signature verification
  passed. `just au-verify` passed. The Mach-O minimum is macOS 14.0 and the only
  exported component symbol is `_MiniChimeraComponentFactory`. The canonical
  identity is bundle ID `umajho.vibumajho.mini-chimera.audio-unit`, component
  triple `aumu nrpn vbum`, and component name `Vibumaĵo: Mini Chimera`.
- The component packager's 41/41 structural-data selfchecks pass.
- `auval` has not been run against an installed component; no installation or
  system registration was performed.

The ad-hoc signature is for local use only, not distribution. OpenGL emits
macOS deprecation warnings during compilation; this is expected for the shared
raylib UI and is not a build failure.
