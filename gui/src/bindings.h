/* Combined C bindings header for the GUI.
 *
 * Translated to a Zig module by build.zig (one addTranslateC step, so raylib,
 * raygui, the engine and the public ChimeraUI API share one C translation
 * unit's types — the Zig 0.17 replacement for a combined @cImport). Include
 * order matters: raygui.h consumes raylib.h types; ChimeraUI.h consumes
 * chimera.h types.
 *
 * ChimeraUI.h (Sources/ChimeraUI/include) is included so the exported Zig
 * API (gui/src/api.zig) and the shared UI (gui/src/ui.zig) use the C
 * header's own translated MCUIHost — the header stays the single source of
 * truth for the public ABI. virtual_midi.h is the standalone virtual-MIDI
 * destination (protocol/queue/voice logic + CoreMIDI shim API); it is
 * declarations only, so plugin-ui's shared translation of this header stays
 * free of any CoreMIDI dependency.
 */
#include "raylib.h"
#include "raygui.h"
#include "chimera.h"
#include "ChimeraUI.h"
#include "virtual_midi.h"
