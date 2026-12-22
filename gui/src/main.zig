//! mini-chimera-nrpn-poc — standalone desktop GUI (thin shell).
//!
//! Everything UI-shaped lives in the shared ChimeraUI (gui/src/ui.zig),
//! exported for the Audio Unit host through gui/src/api.zig and
//! Sources/ChimeraUI/include/ChimeraUI.h. This main owns only what the
//! plugin host provides from its side:
//!   - the raylib GLFW window with raylib's default frame cadence (the AU
//!     build instead uses SUPPORT_CUSTOM_FRAME_CONTROL and the platform
//!     exports in plugin/raylib/rcore_auhost.c);
//!   - the raylib audio stream with its queued mono refills from this
//!     thread;
//!   - one CHIMERA engine instance, driven from this thread only, handed to
//!     the shared UI through the MCUIHost wrappers below — the same routing
//!     every host uses, so the UI never calls the engine directly.
//!
//! Licenses of the parts bound here: raylib (zlib, vendor/raylib), raygui
//! (zlib, vendor/raygui), the CHIMERA engine (MIT, engine/). This file is
//! new code under the repository license.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

comptime {
    // Keep the exported C API (gui/src/api.zig, the ChimeraUI.h surface)
    // compiled and type-checked in every build, standalone included.
    _ = @import("api.zig");
}

// ------------------------------------------------------------------- audio

/// This thread's raylib audio stream and refill buffer (the UI's own audio
/// bookkeeping lives in the shared App: holding/quiet_for via
/// ui.isSounding).
const AudioState = struct {
    device_ok: bool = false, // InitAudioDevice/IsAudioDeviceReady
    ok: bool = false, // the AudioStream loaded and is playable
    stream: c.AudioStream = std.mem.zeroes(c.AudioStream),
    refill: [ui.refill_frames]f32 = @splat(0),
};

/// Queued mono float AudioStream refills from this (GUI) thread: render when
/// the UI says the voice is sounding, never inside a raylib audio callback,
/// and feed silence once the release tail has decayed.
fn refillAudio(app: *ui.App, engine: *c.Chimera, audio: *AudioState) void {
    if (!audio.ok) return;
    var guard: u32 = 0;
    while (c.IsAudioStreamProcessed(audio.stream) and guard < ui.max_refills_per_frame) : (guard += 1) {
        const buf = audio.refill[0..ui.refill_frames];
        if (ui.isSounding(app)) {
            const rc = c.chimera_render(engine, buf.ptr, ui.refill_frames);
            if (rc < 0) {
                // CHIMERA_ERR_NONFINITE: the engine zeroed the buffer and
                // documents chimera_reset as the recovery. This thread owns
                // the engine, so it resets it here; the shared UI then
                // re-mirrors its parameters through the host wrappers.
                @memset(buf, 0);
                c.chimera_reset(engine);
                ui.recoverAfterNonfinite(app);
            }
        } else {
            @memset(buf, 0);
        }
        c.UpdateAudioStream(audio.stream, &audio.refill, ui.refill_frames);
    }
}

// ------------------------------------------------------------ host wrappers

/// The standalone MCUIHost: direct wrappers around this thread's own engine
/// instance (the plugin host instead wraps its render-thread engine and
/// emits NRPNs). The shared UI calls exactly these, never the engine.
///
/// select_phoneme no longer starts anything (the engine already holds the
/// phoneme through start_preview); it only records the pick in
/// HostState.selected — the mirror get_phoneme returns — exactly like the
/// plugin host records its mirror on enqueue. The plugin host emits the
/// pronunciation NRPN instead.
/// The context every wrapper receives: the engine plus the selected
/// phoneme's catalog index (the standalone's get_phoneme mirror).
const HostState = struct {
    engine: *c.Chimera,
    selected: c_int, // engine ARPAbet catalog index (0-based)
};

fn ctxState(context: ?*anyopaque) ?*HostState {
    return @ptrCast(@alignCast(context));
}

/// "AA" — the default phoneme — as an engine catalog index (0 if absent);
/// mirrors the shared UI's own "find AA" default.
fn defaultPhonemeIndex() c_int {
    const count: usize = @intCast(c.chimera_arpabet_count());
    for (0..count) |i| {
        const sym_ptr = c.chimera_arpabet_symbol(@intCast(i));
        if (sym_ptr == null) continue;
        const sym = std.mem.span(@as([*:0]const u8, @ptrCast(sym_ptr)));
        if (std.mem.eql(u8, sym, "AA")) return @intCast(i);
    }
    return 0;
}

fn ctxEngine(context: ?*anyopaque) ?*c.Chimera {
    const st = ctxState(context) orelse return null;
    return st.engine;
}

fn hostGetParameter(context: ?*anyopaque, parameter: c_int) callconv(.c) f32 {
    return c.chimera_get_parameter(ctxEngine(context), ui.paramAt(@intCast(parameter)));
}

fn hostSetParameter(context: ?*anyopaque, parameter: c_int, value: f32) callconv(.c) void {
    _ = c.chimera_set_parameter(ctxEngine(context), ui.paramAt(@intCast(parameter)), value);
}

fn hostSetBodyMix(context: ?*anyopaque, gender: f32, age: f32) callconv(.c) void {
    _ = c.chimera_set_body_mix(ctxEngine(context), gender, age);
}

fn hostGetPitch(context: ?*anyopaque) callconv(.c) f32 {
    return c.chimera_get_pitch(ctxEngine(context));
}

fn hostSetPitch(context: ?*anyopaque, hz: f32) callconv(.c) void {
    _ = c.chimera_set_pitch(ctxEngine(context), hz);
}

fn hostSelectPhoneme(context: ?*anyopaque, symbol: [*c]const u8) callconv(.c) void {
    // Record the pick in the mirror (see the wrapper docs above): find the
    // symbol's engine catalog index. The catalog is unique and stable, so
    // the first match is the entry.
    const st = ctxState(context) orelse return;
    if (symbol == null) return;
    const text = std.mem.sliceTo(symbol, 0);
    const count: usize = @intCast(c.chimera_arpabet_count());
    for (0..count) |i| {
        const sym_ptr = c.chimera_arpabet_symbol(@intCast(i));
        if (sym_ptr == null) continue;
        const sym = std.mem.span(@as([*:0]const u8, @ptrCast(sym_ptr)));
        if (std.mem.eql(u8, sym, text)) {
            st.selected = @intCast(i);
            break;
        }
    }
}

fn hostGetPhoneme(context: ?*anyopaque) callconv(.c) c_int {
    // The mirror the shared UI's per-frame sync adopts; -1 is out of range
    // and therefore ignored by the sync.
    const st = ctxState(context) orelse return -1;
    return st.selected;
}

fn hostStartPreview(context: ?*anyopaque, symbol: [*c]const u8, hz: f32) callconv(.c) c_int {
    // The pitch is already synchronized through hostSetPitch; sounding the
    // phoneme at the passed Hz would be a no-op write.
    _ = hz;
    return c.chimera_start(ctxEngine(context), symbol);
}

fn hostStopPreview(context: ?*anyopaque) callconv(.c) void {
    c.chimera_stop(ctxEngine(context));
}

fn hostIsStarted(context: ?*anyopaque) callconv(.c) c_int {
    return c.chimera_is_started(ctxEngine(context));
}

fn hostBuildHead(context: ?*anyopaque, out: [*c]c.ChimeraHead) callconv(.c) c_int {
    return c.chimera_build_head(ctxEngine(context), out);
}

fn hostParameterGesture(context: ?*anyopaque, parameter: c_int, phase: c_int) callconv(.c) void {
    // Standalone no-op: parameter gesture brackets are an Audio Unit host
    // concept (the plugin maps begin/end to AUEventListenerNotify so the
    // DAW brackets automation). The shared UI's gesture bookkeeping is
    // unchanged; nothing here mirrors or stores the phase.
    _ = context;
    _ = parameter;
    _ = phase;
}

// --------------------------------------------------------------------- main

pub fn main() !void {
    c.InitWindow(ui.window_w, ui.window_h, "mini-chimera-nrpn-poc");
    c.SetTargetFPS(60);

    // Audio: a queued float mono stream refilled from this thread. An absent
    // device or an unloadable stream is reported in the UI, not fatal; the
    // two are tracked separately so teardown matches what succeeded.
    c.InitAudioDevice();
    var audio: AudioState = .{};
    if (c.IsAudioDeviceReady()) {
        audio.device_ok = true;
        c.SetAudioStreamBufferSizeDefault(ui.audio_sub_buffer_frames);
        audio.stream = c.LoadAudioStream(c.CHIMERA_SAMPLE_RATE, 32, 1);
        if (audio.stream.buffer != null) {
            audio.ok = true;
            c.PlayAudioStream(audio.stream);
        }
    }

    var failed = false;
    var app: ?*ui.App = null;
    const created = c.chimera_create();
    if (created == null) {
        std.debug.print("chimera_create failed\n", .{});
        failed = true;
    } else {
        const engine: *c.Chimera = created.?;

        // Engine state follows the controls' initial values (unchanged
        // standalone behavior): defaults into every parameter, pitch A2,
        // then the XY mix. The shared UI reads all of it back through the
        // host wrappers below; it never writes engine state at init.
        var initial: [c.CHIMERA_PARAM_COUNT]f32 = undefined;
        for (0..c.CHIMERA_PARAM_COUNT) |i| {
            const p = ui.paramAt(i);
            initial[i] = c.chimera_parameter_default(p);
            _ = c.chimera_set_parameter(engine, p, initial[i]);
        }
        _ = c.chimera_set_pitch(engine, ui.midiToHz(ui.pitch_default_midi));
        _ = c.chimera_set_body_mix(
            engine,
            initial[@intCast(c.CHIMERA_PARAM_GENDER)],
            initial[@intCast(c.CHIMERA_PARAM_AGE)],
        );

        // Hand the engine to the shared UI through the host callbacks. The
        // context is the HostState above the wrappers: engine + the selected
        // phoneme mirror (get_phoneme), which starts at the default "AA".
        var host_state = HostState{
            .engine = engine,
            .selected = defaultPhonemeIndex(),
        };
        const host = c.MCUIHost{
            .context = @ptrCast(&host_state),
            .get_parameter = &hostGetParameter,
            .set_parameter = &hostSetParameter,
            .set_body_mix = &hostSetBodyMix,
            .get_pitch = &hostGetPitch,
            .set_pitch = &hostSetPitch,
            .select_phoneme = &hostSelectPhoneme,
            .get_phoneme = &hostGetPhoneme,
            .start_preview = &hostStartPreview,
            .stop_preview = &hostStopPreview,
            .is_started = &hostIsStarted,
            .build_head = &hostBuildHead,
            .parameter_gesture = &hostParameterGesture,
        };
        app = ui.create(&host) catch null;
        if (app == null) failed = true; // catalog contract violation (already printed)

        if (app) |a| {
            // The UI's audio status line follows this thread's stream.
            ui.setAudioStatus(a, audio.ok);

            while (!c.WindowShouldClose()) {
                const dt = c.GetFrameTime();
                ui.frame(a, dt);
                refillAudio(a, engine, &audio);
            }

            // Stop on window close (update() covers release and focus loss).
            ui.cancel(a);
            ui.destroy(a);
        }
    }

    if (audio.ok) {
        c.UnloadAudioStream(audio.stream);
    }
    if (audio.device_ok) {
        c.CloseAudioDevice();
    }
    c.CloseWindow();
    if (created != null) c.chimera_destroy(created);
    if (failed) return error.ChimeraInitFailed;
}
