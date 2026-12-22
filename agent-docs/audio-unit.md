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
- The component exposes every synthesis parameter plus pronunciation, its
  dictionary, and master gain (32 total). IDs and defaults come from
  `MiniChimeraParameterCatalog`. Full-state restore validates the entire patch
  before applying it and keeps notes, pedals, preview state, and resampler
  phase out of saved state. Older states without a dictionary restore as
  ARPABET; unsupported dictionary IDs are rejected rather than aliased.
- UI edits emit parameter-specific AU value-change and begin/end-gesture events,
  including discrete pronunciation selections. Ramped automation interpolates
  across blocks; engine parameters use a 32-frame control grid and master gain
  is per-sample. `PresentPreset` reports Default only when the patch actually
  matches it, and Custom otherwise. The pitch display follows the actual note,
  bend, or preview pitch. Gender/age changes preserve the active phoneme and
  retarget its ongoing articulation to the new body without clearing audio
  history.
- `gui/src/ui.zig` is shared by standalone and component contexts. The AppKit
  host uses one main-thread OpenGL context, per-view input/renderer snapshots,
  and lazy initialization. Hidden, detached, miniaturized, or empty-visibility
  views do not initialize or draw. Hiding a view cancels only its local preview;
  host MIDI and audio continue. Multiple visible views are supported.

## MIDI and pronunciation

The wire protocol is defined by the root `README.md` and implemented by
`SwiftPackages/MiniChimera/Sources/ChimeraCore/NRPN.swift`. The exact 39-symbol, case-sensitive
one-letter mapping is in `SwiftPackages/MiniChimera/Sources/ChimeraCore/Pronunciation.swift`; its
historical one-letter ARPABET basis is documented at
<https://en.wikipedia.org/wiki/ARPABET#Symbols>. No numeric phoneme IDs or
multi-letter values are substituted on the wire.

Incoming NRPN changes pronunciation without being echoed. A selection made while
a voice sounds transitions its articulation to the new phoneme at the event's
sample offset while preserving pitch, amplitude, and note state; a silent
selection arms the next voice start. Explicit UI selection emits the complete
transaction once through the host's MIDI-output callback and records a discrete
automation gesture. MIDI transport is deliberately event-list-only: input
selector `0x0107` and output property `63`, using MIDI-1.0 UMP. There is no
legacy byte/packet-list transport. Note handling includes last-note priority,
retrigger/resume, velocity level, per-channel pitch bend and sustain, and panic
controllers. UI preview retains the sequenced-note stack and never opens an
audio device in the component.

## Verification snapshot

- `just run`: standalone startup and audio-stream initialization passed.
- `just test`: 14/14 engine scenarios, 1056/1056 checks, 4.69 s wall time.
- `just test-bridge`: 7/7 bridge scenarios, including concurrent queue and
  snapshot checks, 0.01 s wall time.
- `just test-swift`: 222/222 tests, including protocol, resampling, ramped
  automation, parameter gestures, dictionary/state handling, mid-note phoneme
  transitions, component callbacks, event-list MIDI, and two visible views
  followed by a hidden stop check. The UI smoke scenario takes 0.486 s. The
  SwiftPM package root is `SwiftPackages/MiniChimera/` (`swift test --package-path
  SwiftPackages/MiniChimera`, native build system — the toolchain's default
  swiftbuild system would hoist the manifest to a workspace root and build
  there instead).
- `just test-component-host`: 80/80 checks through the real built component and
  Core Audio APIs, including NRPN input, audible notes, no MIDI echo, state
  restore, and Cocoa UI discovery. No installation was needed.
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
