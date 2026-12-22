/* raygui 5.0, compiled exactly once for the mini-chimera GUI.
 *
 * raygui is zlib-licensed (vendor/raygui, commit
 * 020a61bebcbe288b4414de3416e219ef40af847a); raylib (headers here) is
 * zlib-licensed (vendor/raylib, commit
 * dbc56a87da87d973a9c5baa4e7438a9d20121d28). raylib is compiled directly from
 * the vendor submodule (its own build.zig does not build under Zig 0.17.1)
 * and its optional raygui integration is not used at all, so this file is the
 * only place where RAYGUI_IMPLEMENTATION is defined. The Zig side consumes
 * the same headers through one translate-c module over gui/src/bindings.h
 * (see the addTranslateC step in build.zig), so both sides see identical
 * types.
 *
 * Below, the per-view raygui editor-state exports of the ChimeraUI API
 * (Sources/ChimeraUI/include/ChimeraUI.h) are also new code under the
 * repository license.
 */
#define RAYGUI_IMPLEMENTATION
#include "raygui.h"
#include "ChimeraUI.h"

// raygui keeps live text-box editor state in two file-scope counters (both
// static inside raygui.h's implementation section above): the caret offset
// shared by all GuiTextBox controls and the key auto-repeat counter. A host
// multiplexing several MCUI views over one process-global raygui saves and
// restores them alongside the CoreData snapshot
// (mcui_core_state_export/import in plugin/raylib/rcore_auhost.c), so each
// view's focused text editor keeps its own caret and repeat phase.
void mcui_raygui_cursor_state_save(MCUICursorState *out)
{
    if (out == NULL) return;
    out->text_box_cursor_index = textBoxCursorIndex;
    out->auto_cursor_counter = autoCursorCounter;
}

void mcui_raygui_cursor_state_restore(const MCUICursorState *state)
{
    if (state == NULL) return;
    textBoxCursorIndex = state->text_box_cursor_index;
    autoCursorCounter = state->auto_cursor_counter;
}
