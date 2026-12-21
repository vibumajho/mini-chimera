/* raygui 5.0, compiled exactly once for the mini-chimera GUI.
 *
 * raygui is zlib-licensed (vendor/raygui, commit
 * 020a61bebcbe288b4414de3416e219ef40af847a); raylib (headers here) is
 * zlib-licensed (vendor/raylib, commit
 * dbc56a87da87d973a9c5baa4e7438a9d20121d28). raylib is compiled directly from
 * the vendor submodule (its own build.zig does not build under Zig 0.17.1)
 * and its optional raygui integration is not used at all, so this file is the
 * only place where RAYGUI_IMPLEMENTATION is defined. The Zig side consumes
 * the same three headers through one translate-c module over
 * gui/src/bindings.h (see the addTranslateC step in build.zig), so both sides
 * see identical types.
 */
#define RAYGUI_IMPLEMENTATION
#include "raygui.h"
