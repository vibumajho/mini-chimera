> Archived from `agent-docs/handoffs/current.md` on 2026-12-22T17:45:35Z.
> This is an immutable snapshot; only this archive note and the relative links
> required by its location were added or changed.

# Handoff: full-physics CHIMERA desktop PoC

Written 2026-12-22, immediately before the principal-requested local commit.

## Repository state

- Base HEAD while writing: `086c93c4ec221be5a2c65f430a26a8b0488127ee`.
- The engine, GUI, build/tooling, notices, and this handoff are uncommitted while
  writing and are intended for that one local commit. No push is requested.
- Vendored source revisions: FM-1 CHIMERA
  `482e18add3e94443bc18b3731ff6105518549543`; raylib 6.0
  `dbc56a87da87d973a9c5baa4e7438a9d20121d28`; raygui 5.0
  `020a61bebcbe288b4414de3416e219ef40af847a`.
- Architecture and usage: [`../desktop-poc.md`](../../desktop-poc.md).
- Dependency admission: [`../tool-ledger.md`](../../tool-ledger.md).
- Third-party attribution: [`../../NOTICE.md`](../../../NOTICE.md) and the folder
  notices it indexes.

## Implemented state

- `engine/` is a C, IO-free, literal full-physics FDTD engine with a public API
  in `../../../engine/include/chimera.h`. It uses double precision at 44.1 kHz,
  caller-owned audio buffers, independent instances, deterministic reset,
  nonfinite-output recovery, phoneme start/stop gestures, body mixing, source
  and articulator parameters, and head snapshots.
- Imported code is limited to the human phoneme-level path and head model.
  Text/G2P, dictionaries, Klatt/external duration planning, words, songs,
  beatbox, animals, FM-1 waveguide/fast paths, firmware IO, and MPL application
  code are not imported.
- `gui/` uses Zig with the vendored C raylib/raygui. The fixed 640×400 UI has a
  compact clipped head card; Voice/Tongue/Mouth parameter tabs; categorized
  ARPAbet selection; direct note selection and precise Hz editing; nearest-note
  and cent labels; and an atomic Gender × Age XY control.
- The green current-phoneme button is the hold-to-sound control. Numeric values
  support vertical drag, double-click inline editing, filtered numeric/percent
  input, and coarse/fine wheel adjustment. Press-origin ownership prevents XY,
  numeric, button, blank-space, and hold gestures from leaking into sliders.
  Wheel targets highlight on hover. Inline editors commit on Enter/outside and
  retain only one keyboard focus owner.
- Raylib audio uses two 2048-frame sub-buffers and exact 2048-frame refills;
  partial refills are never used because raylib zero-fills their remainder.
- Root `build.zig` builds all local C/Zig sources without network-fetched build
  dependencies. `justfile` provides build/run/test/clean. The Python standard
  library test runner builds once through Zig, then runs independent scenarios
  in parallel with 20-second timeouts and exact check-count validation.

## Verification snapshot

- `just build`: passed.
- `just test`: Debug, 12/12 scenarios, 820/820 checks, 4.65 s wall time.
- `zig build test -Doptimize=ReleaseSafe`: 12/12 scenarios, 820/820 checks,
  0.25 s wall time.
- `zig fmt --check build.zig gui/src/main.zig`: passed.
- Final GUI startup smoke: window remained running for 3.00 s and was then
  terminated by the test harness. Earlier detailed probes verified the audio
  refill cadence and continuous engine output.
- Imported MIT license and files declared byte-identical were checked against
  the pinned vendor source. Static review found no engine IO or live FM-1
  branches, and exactly one raygui implementation translation unit.

## Limits and next work

- All bodies intentionally share the generated male full-physics topology;
  anatomy, calibrated phoneme tables, scale, default pitch, and glottis port
  follow the body/blend, but network resolution and other constants remain male.
  Exact per-body generated topologies are future fidelity work.
- No upstream acoustic parity or subjective listening result is claimed. A
  focused interactive pass over popup, drag, wheel, inline-edit, hold, and
  capture behavior remains useful because startup smoke does not exercise every
  gesture audibly.
- The GUI selector lists the 39 base ARPAbet symbols. IPA input remains an
  engine API rather than a GUI text field. Raygui 5.0 does not provide mouse
  drag text-range selection.
- MIDI/NRPN remains the eventual integration goal and is not implemented in
  this PoC.
