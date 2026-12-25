# Desktop full-physics PoC

## Layout

- `engine/include/chimera.h` is the public C API.
- `engine/src/` contains the IO-free full-physics engine. Its synthesis time
  advances only through `chimera_render`; it does not open audio devices, read
  clocks, access files, or perform network IO. Allocation is confined to
  `chimera_create` and `chimera_destroy`.
- `engine/tests/test_engine.c` provides independent test scenarios.
- `gui/src/ui.zig` contains the host-independent controls and renderer.
- `gui/src/main.zig` is the standalone shell and owns the raylib window,
  input, queued audio stream, direct engine host callbacks, and the
  standalone-only virtual-MIDI feature. Its protocol, voicing, and bounded
  queue live in `gui/src/virtual_midi.c`; the CoreMIDI endpoint lifecycle is
  in `gui/src/virtual_midi_coremidi.c`; main-thread glue is in
  `gui/src/virtual_midi.zig`. None of these objects links into the AU UI.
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
**SELECT** button opens a selector whose top-level dictionary strip sits above
the category and phoneme panes. The IPA dictionary offers all 99 simple and
composite phonemes as ASCII X-SAMPA; the ARPAbet dictionary offers the 39 base
ARPAbet symbols with X-SAMPA secondary. Manner categories filter only the
active dictionary. Both dictionaries select canonical IPA through the same
host callback, and no IPA font is loaded. Overlapped background controls are
input-masked while a popup owns that area, so clicking the dictionary strip
cannot also trigger a background transport control. The catalog and exchange mapping are
described in [`pronunciation-protocol.md`](pronunciation-protocol.md).

The left column places pitch between the body controls and pronunciation: a
54 px note button, a 4 px gap, and a 92 px exact-Hz field at y332, followed by
the 40 px green phoneme/SELECT row at y356. The pitch popup opens upward.
The right column places the category tabs and slider grid first (ending at
y326), then leaves a clear gap before the standalone's **VIRTUAL MIDI** toggle
and status panel at y374. That area is hidden in the AU. The audio-off warning
uses the gap instead of overlapping another control.

Choose a musical note directly from the pitch popup, or double-click the Hz
value to enter an exact frequency. Off-note frequencies show the nearest note
and a cent offset, for example `D3+36¢`. The **Body** XY pad and its gender/age
readouts are disabled and fixed at Male/Adult while the engine has no genuine
alternative anatomical structures. The whole group is muted, and hovering it
shows the not-allowed cursor in both the standalone and AU. Their capture,
editing, and gesture code is preserved for future use; see [`todo.md`](todo.md).
If no audio device is
available, the head and controls remain usable and the GUI reports silent
operation.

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

## Standalone virtual MIDI

Virtual MIDI is **off by default** and belongs only to the standalone program;
the AU does not create an endpoint. Use the standalone window's **VIRTUAL
MIDI** toggle; its status line shows `OFF`, `UNAVAILABLE`, or the enabled
endpoint name. The window title remains constant. Names include the process
ID, so multiple standalone instances can publish independent destination/source
pairs simultaneously.

The feature publishes a CoreMIDI destination and source. A DAW sends MIDI 1
note, control-change, and pitch-bend messages to the destination; the source
emits user-originated parameter CC and preview-note output for recording. The
approved CC assignments, preview RPN/pitch-bend sequence, and loop-prevention
rules are specified in [`midi-output.md`](midi-output.md). The read callback
only assembles and enqueues complete messages into a bounded preallocated SPSC
queue. The GUI thread drains that queue and alone calls the engine.
Pronunciation retains the dictionary-based exchange in
[`pronunciation-protocol.md`](pronunciation-protocol.md). Note handling keeps
per-channel key, sustain, and bend state with global last-note priority.
Turning the endpoint off resets the decoders and note state and releases a
MIDI-owned voice instead of leaving it stuck. Mouse preview temporarily takes
the engine while preserving the MIDI key stack; a MIDI note-on cancels that
preview, and a genuine preview release resumes the held key or stops. A stale
mouse release cannot stop a MIDI-owned voice.

`just test-virtual-midi` builds the platform-free test executable once and
runs its independent protocol, parser, queue, voicing, and output scenarios
through `Scripts/run_tests.py`. The same recipe runs the `test-vm-engine`
integration proofs through the real parser, voice arbitration, and synthesis
engine, including rendered-audio checks for ordinary notes and returned
preview echoes. Neither part requires a MIDI device.

## Scope and current model

The PoC uses CHIMERA's literal full-physics FDTD path with double-precision
internal arithmetic at 44.1 kHz. The engine remains IO-free: text handling,
word/syllable planning, automatic phoneme lengths, songs, beatbox, animals,
MIDI, FM-1 waveguide/optimized backends, and firmware IO are deliberately
excluded from it. MIDI belongs to the standalone shell described above, not
to synthesis. Internal gestures still provide articulatory attacks, releases,
diphthong transitions, taps, trills, and stop/affricate release behavior.

The current engine uses only the generated adult-male full-physics network
topology, anatomy, calibrated phoneme tables, and 112 Hz default speaking pitch.
The former female/child alternatives and three-body blending were pseudo
structures built around that same male topology and have been removed. Public
body/gender/age entry points remain as fixed-Male compatibility plumbing:
getters report Male and zero, finite mix writes have no effect, and selecting
Female or Child through `chimera_set_body` is rejected. Real alternative
anatomies are future work tracked in [`todo.md`](todo.md), not a claim of the
current implementation.
