/* Combined C bindings header for the GUI.
 *
 * Translated to a Zig module by build.zig (one addTranslateC step, so raylib,
 * raygui and the engine share one C translation unit's types — the Zig 0.17
 * replacement for a combined @cImport). Include order matters: raygui.h
 * consumes raylib.h types.
 */
#include "raylib.h"
#include "raygui.h"
#include "chimera.h"
