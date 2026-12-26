# Handoff: fixed-Male engine and disabled body-mix UI

> Archived 2026-12-26T115756Z from `agent-docs/handoffs/current.md` before the AU input, undo, automation, and multi-view handoff.

Written 2026-12-25, at the principal's explicit request, immediately before the requested commit.
This handoff records the completed removal of the pseudo anatomical structures and the shared
standalone/AU presentation of the disabled body-mix controls.

## Repository state

- HEAD while writing: `2a2d45be0b08ccdb41417097a2ae8fe81f56be9e`.
- All implementation, test, and documentation changes described below are **uncommitted** at the
  time of writing. The principal explicitly requested this handoff and a following local commit.
- Previous snapshot:
  [`2026-12-25-213648Z-before-fixed-male-handoff.md`](2026-12-25-213648Z-before-fixed-male-handoff.md).
- Canonical references: [`../../todo.md`](../../todo.md), [`../../desktop-poc.md`](../../desktop-poc.md),
  [`../../audio-unit.md`](../../audio-unit.md), [`../../midi-output.md`](../../midi-output.md),
  [`../../phoneme-sequencing.md`](../../phoneme-sequencing.md), and
  [`../../../engine/NOTICE.md`](../../../engine/NOTICE.md).

## Implemented state

### Fixed-Male engine and compatibility API

- The pseudo female/child anatomical definitions, their calibrated phoneme/vowel tables, and
  three-body blending behavior were removed. The engine uses only the imported adult-male anatomy,
  calibrated tables, full-physics topology, and 112 Hz default speaking pitch.
- `voice_bodies.h` and `ch_phon_data.h` carry explicit port-modification provenance: their retained
  male data is unchanged, and they are no longer represented as fresh generator output.
- Public body/gender/age symbols, enum values, function signatures, parameter addresses, and
  `0...1` parameter metadata remain for host compatibility and future genuine structures.
- `chimera_get_body` reports Male; gender/age getters return zero. Male and Blended body selection
  succeed as no-ops, Female/Child selection is rejected, and finite gender/age/body-mix writes are
  accepted without changing state. NULL handles, bad enums, and non-finite values retain their
  previous rejection behavior.
- Unused blend storage and active morph paths were removed. `ch_phoneme_retarget` remains as
  dormant reusable support for future table changes.

### AU normalization and saved state

- The central ChimeraAudio producer clamp normalizes every finite gender/age value to zero for
  immediate writes, atomic body-mix commands, scheduled events, ramps, and optimistic mirrors.
- The AU parameter catalog applies the same normalization to saved-state values. Pre-allocation
  patch restoration also prevents stale finite body values from reaching a fresh engine.
- Existing AU parameter addresses, commands, and body-mix plumbing remain intact. Inert writes do
  not disturb active phonemes, pitch, preview state, note identity, or rendered audio.

### Disabled shared UI and visible disability

- `gui/src/ui.zig` keeps the body-mix implementation behind `body_mix_enabled = false`. The X–Y
  pad and both gender/age readouts reject pad dragging, wheel changes, value dragging, double-click
  editing, and text commits. The marker and local mirrors are pinned at Male/Adult.
- The whole body-control group is visibly muted: pad background and border, axis labels, marker,
  gender/age labels, and numeric values. Active-mode colors and all dormant interaction code remain
  available for future re-enablement.
- Hovering the disabled pad or readouts requests `MOUSE_CURSOR_NOT_ALLOWED`; popups and captured
  background input suppress that request. Cursor requests are deduplicated per view.
- The AU backend exposes the requested raylib cursor to `MiniChimeraView`, which maps it to native
  `NSCursor.operationNotAllowed` or `.arrow`. A process-wide weak owner prevents stale views from
  overriding a newer view's cursor, including the enter/exit race between two visible views.
  Exit, hiding, and teardown restore the arrow only for the current owner.

### TODO and documentation

- `agent-docs/todo.md` separates **FIXME** from **TODO** and labels entries **Principal** or
  **Agent**. It covers the confirmed AU replay bug, genuine future anatomical structures, eventual
  body-mix re-enablement, sequencing research, UI interaction coverage, and installed-component
  `auval` validation.
- The TODO explicitly recognizes that the principal has already exercised the component through
  Logic Pro. It does not misstate interactive host validation as outstanding; only the separate
  installed-component `auval` check remains unperformed.
- Canonical engine, desktop, AU, MIDI-output, sequencing, UI-header, and attribution documentation
  was updated. Human-maintained documentation was not touched.

## Verification snapshot

- `just build`: passed after the final UI/cursor changes.
- `just test`: **16/16 scenarios, 3756/3756 checks**, 4.74 s wall time. Every scenario remained
  below the 20 s ceiling.
- `just au`: passed after the final UI/cursor changes, including **41/41 packager self-checks** and
  ad-hoc signature verification. Only the existing OpenGL/SwiftPM deprecation warnings appeared.
- `just test-swift`: **259/259 tests passed**; the final post-cursor run took 4.24 s.
- `just test-virtual-midi`: **22/22 scenarios, 535/535 checks**, plus **100/100 real-engine
  integration checks**; 0.03 s runner wall time.
- `just test-bridge`: **7/7 scenarios, 248/248 checks**, 0.01 s runner wall time.
- `just test-component-host`: **94/94 checks passed**; the final post-cursor host scenario took
  0.34 s.
- `just au-verify`: bundle structure and ad-hoc signature passed after the final build.
- Documentation-link checks and `git diff --check` passed. The new handoff and archive received an
  additional explicit relative-link check.

## Outstanding work and boundaries

- The confirmed AU first-selection replay bug is unchanged: replaying
  `A → A → B → B → C → C` from initial pronunciation `D` still needs diagnosis and a fix. Its
  reproduction and principal/agent ownership are recorded in [`../../todo.md`](../../todo.md).
- Real alternative anatomical structures are future work. The retained enum values and dormant UI
  code are compatibility scaffolding, not claims that female, child, or blended voices still exist.
- No installed-component `auval`, component installation, or system registration was performed.
  The final visual/cursor behavior was build- and host-tested but not manually inspected in a new
  interactive UI run.
- No `x-smart` agent was used, per the principal's session-specific instruction. Implementation and
  validation used GLM 5.3 Flash and DeepSeek 4.1 Flash subagents; this handoff was written directly
  by the main agent.
