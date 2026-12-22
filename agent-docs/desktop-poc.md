# Desktop full-physics PoC

## Layout

- `engine/include/chimera.h` is the public C API.
- `engine/src/` contains the IO-free full-physics engine. Its synthesis time
  advances only through `chimera_render`; it does not open audio devices, read
  clocks, access files, or perform network IO. Allocation is confined to
  `chimera_create` and `chimera_destroy`.
- `engine/tests/test_engine.c` provides independent test scenarios.
- `gui/src/ui.zig` contains the host-independent controls and renderer.
  `gui/src/main.zig` is the standalone shell and owns the raylib window,
  input, queued audio stream, and direct engine host callbacks.
- `gui/src/api.zig` exports the shared UI through
  `SwiftPackages/MiniChimera/Sources/ChimeraUI/include/ChimeraUI.h`. The `plugin-ui` build step creates
  `zig-out/lib/libChimeraUI.a` for the Audio Unit component; its custom
  backend is `plugin/raylib/rcore_auhost.c`.
- `gui/src/raygui_impl.c` is the sole raygui implementation translation unit.
- `Scripts/run_tests.py` runs the already-built scenarios in parallel with
  bounded timeouts. It does not compile anything.
- `build.zig` builds the engine, the vendored C raylib/raygui sources, the Zig
  GUI, and the test executable. The build uses only local source and system
  platform libraries/frameworks.

The imported engine's provenance and licence are in
[`engine/NOTICE.md`](../engine/NOTICE.md). Tool admission is recorded in
[`tool-ledger.md`](tool-ledger.md). The Audio Unit component architecture and
its build/verification commands are in [`audio-unit.md`](audio-unit.md).

## Commands

Run from the repository root:

```sh
just build
just test
just run
```

`just run` builds the GUI in ReleaseSafe mode and opens it. The executable is
installed as `zig-out/bin/mini-chimera` by `just build`.

## GUI

The fixed 640×400 window uses a compact head card and plugin-style controls.
The green current-phoneme button is the hold-to-sound control: press it and
release anywhere to stop. Its category appears inside the button. The adjacent
**SELECT** button opens a two-pane selector that organizes the engine's 39 base
ARPAbet symbols by category and keeps longer lists scrollable. Direct IPA
remains available through the engine API rather than a GUI text field.

Choose a musical note directly from the pitch popup, or double-click the Hz
value to enter an exact frequency. Off-note frequencies show the nearest note
and a cent offset, for example `D3+36¢`. Drag the **Body** XY pad to blend gender
(male to female, horizontally) and age (adult to child, vertically); dragging
remains captured and clamped when the pointer leaves the pad. Body-mix changes
preserve the sounding phoneme and morph its articulation to the new body rather
than stopping it. If no audio device is available, the head and controls remain
usable and the GUI reports silent operation.

Parameters are organized into **Voice**, **Tongue**, and **Mouth** tabs, with a
two-column grid for the active category. Vertical-drag a numeric value to adjust
it, double-click to edit inline, or use the mouse wheel over a parameter.
Wheel-enabled targets highlight on hover; sliders engage only when a drag starts
directly on the slider, not when the pointer enters during another gesture.
Wheel adjustment uses coarse steps by default and fine steps with Shift. Numeric
editors accept context-appropriate digits, a decimal point, and a leading minus
for signed ranges; normalized controls also accept a trailing percent sign, so
`50%` becomes `0.5`. Enter or clicking elsewhere commits; invalid input is not
applied. Only the focused text field receives keyboard input. The head uses the
engine's current articulator positions and rebuilds at a bounded rate.
Audio is rendered into a preallocated mono float buffer and queued from the GUI
thread; raylib's audio callback never calls the engine. Each of the stream's two
sub-buffers holds 2048 frames, and every refill writes exactly 2048 frames.
Raylib zero-fills the unused remainder of a partial sub-buffer update, so this
size equality is required to avoid periodic silence during playback.

## Scope and current model

The PoC uses CHIMERA's literal full-physics FDTD path with double-precision
internal arithmetic at 44.1 kHz. Text handling, dictionaries, word/syllable
planning, automatic phoneme lengths, songs, beatbox, animals, MIDI, FM-1
waveguide/optimized backends, and firmware IO are deliberately excluded.
Internal gestures still provide articulatory attacks, releases, diphthong
transitions, taps, trills, and stop/affricate release behavior.

As approved for this first PoC, every body uses the generated male full-physics
network topology. Anatomy, calibrated phoneme tables, body scale, default pitch,
and glottis-port length/slit follow the selected body or blend; network
resolution, noise-source placement resolution, wall constants, and the other
network constants remain male. Exact per-body generated topologies are a later
fidelity improvement, not a claim of the current implementation.
