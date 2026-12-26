# Handoff: AU input, undo, automation, and multi-view fixes

Written 2026-12-26, at the principal's explicit request, immediately before the requested commit.
This handoff records fixes for AU text editing, disabled-control cursors, slider undo granularity,
pronunciation automation mapping, and simultaneous AU editor rendering.

## Repository state

- HEAD while writing: `206e0b33fc3444a4ddf3512cbfd286b32bb262be`.
- All implementation, test, and documentation changes described below are **uncommitted** at the
  time of writing. The principal explicitly requested this handoff, any necessary TODO update, and
  a following local commit.
- Previous snapshot:
  [`archive/2026-12-26-115756Z-before-au-input-automation-handoff.md`](archive/2026-12-26-115756Z-before-au-input-automation-handoff.md).
- Canonical references: [`../audio-unit.md`](../audio-unit.md), [`../todo.md`](../todo.md),
  [`../desktop-poc.md`](../desktop-poc.md), and
  [`../../SwiftPackages/MiniChimera/Sources/ChimeraUI/include/ChimeraUI.h`](../../SwiftPackages/MiniChimera/Sources/ChimeraUI/include/ChimeraUI.h).

## Implemented state

### AU text input and native cursor handling

- `MiniChimeraView` no longer injects AppKit control/function characters into raygui's text queue.
  Backspace therefore arrives only as raylib `KEY_BACKSPACE`, rather than as both that key and a DEL
  character that raygui inserted before deleting it again. Printable layout-dependent text remains
  unchanged.
- Each view stores its latest raylib cursor request. `.cursorUpdate` and `cursorUpdate(with:)`
  reassert the native cursor when AppKit or the host resets it, while coordinate-based containment
  and the existing process-wide weak owner prevent stale views from fighting over the cursor.

### Conventional one-step undo gestures

- Grid-slider gestures begin on mouse-down, before `GuiSlider` or any parameter write, and end on
  release, focus loss, or cancellation. This follows Apple's AU gesture guidance and lets the host
  capture the value that preceded the drag.
- Repeated slider changes retain one open bracket. The previous implementation ended and restarted
  the gesture on every changed frame, which allowed Logic to expose intermediate drag values as
  separate undo states. Empty press/release brackets contain no value events.
- Value dragging, wheel steps, text commits, dormant X–Y pad behavior, and host synchronization keep
  their existing paths. A headless regression executable drives the real gesture state machine and
  proves ordered press/value/release streams, empty brackets, cancellation, and re-bracketing.

### Pronunciation automation and mirror synchronization

- Inspection of the principal-supplied Logic project found native pronunciation automation on
  parameter-list index 29; `/p/` is catalog row 28. The principal reproduced the mismatch in Read
  mode with a 128-frame buffer, including repeated `/p/` nodes.
- AU automation previously used incompatible fractional-value policies: some paths rejected
  fractional indices, one render-list ramp path silently dropped them, and another rounded them.
  `Pronunciation.quantizedAutomationValue` is now the single conversion: finite values clamp to
  `0...98` before integer conversion and round with `.toNearestOrAwayFromZero`; non-finite values
  remain invalid. Exact integer nodes and strict saved-state validation are unchanged.
- Immediate `SetParameter`, scheduled immediate/ramped events, and direct render-list events all
  use the canonical conversion. Mirrors and `GetParameter` expose the accepted integer. A refused
  pronunciation queue push no longer moves the optimistic mirror.
- The indexed pronunciation parameter no longer advertises `CanRamp`; continuous engine parameters
  and master gain retain it. Existing pronunciation ramps remain stepped: no intermediate catalog
  row applies or mirrors, and the quantized target selects at the ramp end, as the principal chose.

### Multiple simultaneous AU editors

- The old renderer repeatedly cleared and retargeted one `NSOpenGLContext` between views, which
  caused flashing and reset each alternating view's frame delta to zero.
- A persistent primary context now owns the one-time raylib initialization and shared GL object
  group. Every view has its own permanently attached context created with the same pixel format and
  `share: primary`. Frames no longer clear or reassign another view's drawable, and first-view
  teardown leaves later views and the primary alive.
- `mcui_set_viewport` reapplies rlgl's non-shared depth, blend, cull, seamless-cubemap, and clear-
  depth state to the current context. Per-view frame clocks continue when another view renders.
- The physical-display smoke test proves distinct attached contexts, continued head rebuilds on
  both views, first-view teardown without disturbing the second, and clean hidden-view shutdown.

## Verification snapshot

- `just build` and `zig build plugin-ui`: passed.
- `just test`: **16/16 scenarios, 3756/3756 checks**, 4.74 s wall time; every scenario remained
  below the 20 s ceiling.
- `just test-virtual-midi`: **22/22 scenarios, 535/535 checks**, plus **100/100 real-engine
  integration checks**; combined recipe 2.60 s including build.
- `just test-bridge`: **7/7 scenarios, 248/248 checks**, 0.03 s runner wall time.
- `zig build test-ui-gesture`: **16/16 checks**; the test binary takes about 0.006 s.
- `just test-swift`: **275/275 tests passed**, including fractional pronunciation conversion,
  stepped ramps, queue-refusal mirrors, same-block pronunciation/note ordering, text input, and the
  visible two-window scenario. Final parallel run: 2.87 s.
- `just au`: production component build and ad-hoc signing passed, including **41/41 packager
  self-checks**. Only the existing OpenGL/SwiftPM deprecation warnings appeared.
- `just test-component-host`: **94/94 checks**, 0.31 s host scenario. No installation was needed.
- `just au-verify`: component structure and ad-hoc signature passed.
- `git diff --check`: passed. Documentation links, including explicit new handoff/archive relative
  links, were checked before commit.

## Outstanding work and boundaries

- The separate AU first-selection replay FIXME, future genuine anatomical structures, sequencing
  research, disabled X–Y interaction coverage, and installed-component `auval` remain in
  [`../todo.md`](../todo.md). The pronunciation automation work here does not claim to fix that
  older first-A reproduction.
- No component installation, system registration, installed-component `auval`, or interactive Logic
  playback was performed. The principal will manually install/rescan the new component and replay
  the supplied project to confirm the host-specific fixes.
- The undo regression drives the gesture state machine through the same call sequence but does not
  execute `drawControls` itself; visible AU undo and cursor behavior still require host inspection.
- No `x-smart` agent was used, per the principal's session-specific instruction. Implementation and
  validation used GLM 5.3 Flash and DeepSeek 4.1 Flash subagents; this handoff and its archive were
  written directly by the main agent.
