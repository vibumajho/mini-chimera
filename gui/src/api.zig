//! ChimeraUI — exported C surface (the static library's Zig half).
//!
//! The public API is Sources/ChimeraUI/include/ChimeraUI.h; every type here
//! comes from that header through the shared translate-c module
//! (gui/src/bindings.h → c.MCUIHost, c.MCUICursorState), so the C header and
//! the implementation cannot drift. The platform half of the API (raylib
//! backend, CORE snapshots, input injection) is C: plugin/raylib/
//! rcore_auhost.c and gui/src/raygui_impl.c.
//!
//! This file is new code under the repository license.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

export fn mcui_create(host: ?*const c.MCUIHost) ?*ui.App {
    if (host == null) return null;
    return ui.create(host.?) catch null;
}

export fn mcui_destroy(ui_ptr: ?*ui.App) void {
    if (ui_ptr) |m| ui.destroy(m);
}

export fn mcui_frame(ui_ptr: ?*ui.App, dt: f32) c_int {
    if (ui_ptr == null) return -1;
    ui.frame(ui_ptr.?, dt);
    return 0;
}

export fn mcui_cancel(ui_ptr: ?*ui.App) void {
    if (ui_ptr) |m| ui.cancel(m);
}

export fn mcui_is_sounding(ui_ptr: ?*const ui.App) c_int {
    if (ui_ptr == null) return 0;
    return if (ui.isSounding(ui_ptr.?)) 1 else 0;
}

export fn mcui_recover_after_nonfinite(ui_ptr: ?*ui.App) void {
    if (ui_ptr) |m| ui.recoverAfterNonfinite(m);
}

export fn mcui_set_audio_status(ui_ptr: ?*ui.App, audio_ok: c_int) void {
    if (ui_ptr) |m| ui.setAudioStatus(m, audio_ok != 0);
}

export fn mcui_preferred_width() c_int {
    return ui.preferred_width;
}

export fn mcui_preferred_height() c_int {
    return ui.preferred_height;
}
