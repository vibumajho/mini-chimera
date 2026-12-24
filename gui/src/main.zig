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
//!     every host uses, so the UI never calls the engine directly;
//!   - the standalone-only virtual-MIDI destination and source (gui/src/
//!     virtual_midi.*): off by default (no CoreMIDI client/endpoint exists
//!     until toggled), toggled from the shared UI's in-window control with
//!     the actual status published back to that control, incoming messages
//!     drained on this thread — the CoreMIDI callback only enqueues
//!     complete messages into bounded preallocated storage and never
//!     touches the engine, allocation or UI/audio — and UI-originated
//!     output (parameter CCs, preview notes, pronunciation selections)
//!     sent through the source (see the wrapper comments below and
//!     gui/src/virtual_midi.zig).
//!
//! Licenses of the parts bound here: raylib (zlib, vendor/raylib), raygui
//! (zlib, vendor/raygui), the CHIMERA engine (MIT, engine/). This file is
//! new code under the repository license.

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const vm = @import("virtual_midi.zig");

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
fn refillAudio(
    app: *ui.App,
    engine: *c.Chimera,
    audio: *AudioState,
    midi: *vm.VirtualMidi,
) void {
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
                // re-mirrors its parameters through the host wrappers, and
                // the MIDI keys/ownership die with the voice so neither a
                // resume nor a stale mouse release acts on the dead sound.
                @memset(buf, 0);
                c.chimera_reset(engine);
                midi.engineReset();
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
/// select_phoneme records the pick in HostState.selected — the mirror
/// get_phoneme returns — exactly like the plugin host records its mirror on
/// enqueue. A sounding standalone voice (MIDI or mouse preview) transitions
/// to the pick; a silent one only arms it. Both hosts also emit the
/// pronunciation NRPN for an explicit selection: the plugin through its
/// render-cycle MIDI output, the standalone through the virtual source when
/// enabled (vm.pronunciationSelected — emitted even for a re-selection of
/// the same phoneme, AU uiSelectPhoneme parity).
/// The context every wrapper receives: the engine, the selected phoneme's
/// catalog index (the standalone's get_phoneme mirror), and the virtual-MIDI
/// arbitration state the preview wrappers route through.
const HostState = struct {
    engine: *c.Chimera,
    selected: c_int, // canonical engine catalog index (0..98; chimera_phoneme_*)
    vm: *vm.VirtualMidi,
};

fn ctxState(context: ?*anyopaque) ?*HostState {
    return @ptrCast(@alignCast(context));
}

/// "AA" — the default phoneme — as a canonical catalog index (0 if the
/// engine does not resolve it); mirrors the shared UI's own "find AA"
/// default. The canonical catalog keeps the existing ARPAbet entries at
/// indices 0..38 and appends the IPA-only entries, so base ARPAbet symbols
/// resolve through the same chimera_phoneme_index the IPA symbols use.
fn defaultPhonemeIndex() c_int {
    const idx = c.chimera_phoneme_index("AA");
    return if (idx < 0) 0 else idx;
}

fn ctxEngine(context: ?*anyopaque) ?*c.Chimera {
    const st = ctxState(context) orelse return null;
    return st.engine;
}

fn hostGetParameter(context: ?*anyopaque, parameter: c_int) callconv(.c) f32 {
    return c.chimera_get_parameter(ctxEngine(context), ui.paramAt(@intCast(parameter)));
}

fn hostSetParameter(context: ?*anyopaque, parameter: c_int, value: f32) callconv(.c) void {
    // UI-originated change: apply to the engine, then record the accepted
    // (engine-held) value as the mapped channel-1 CC when it actually
    // changed — the standalone's parameter-automation output path.
    const st = ctxState(context) orelse return;
    const p = ui.paramAt(@intCast(parameter));
    const before = c.chimera_get_parameter(st.engine, p);
    _ = c.chimera_set_parameter(st.engine, p, value);
    const after = c.chimera_get_parameter(st.engine, p);
    st.vm.parameterChanged(@intCast(parameter), before, after);
}

fn hostSetBodyMix(context: ?*anyopaque, gender: f32, age: f32) callconv(.c) void {
    // UI-originated mix change: apply atomically, then record only the
    // sides the engine actually accepted changed (the XY pad and wheel
    // nudges often move one side at a time).
    const st = ctxState(context) orelse return;
    const gender_param = ui.paramAt(@intCast(c.CHIMERA_PARAM_GENDER));
    const age_param = ui.paramAt(@intCast(c.CHIMERA_PARAM_AGE));
    const before_gender = c.chimera_get_parameter(st.engine, gender_param);
    const before_age = c.chimera_get_parameter(st.engine, age_param);
    _ = c.chimera_set_body_mix(st.engine, gender, age);
    const after_gender = c.chimera_get_parameter(st.engine, gender_param);
    const after_age = c.chimera_get_parameter(st.engine, age_param);
    st.vm.parameterChanged(@intCast(c.CHIMERA_PARAM_GENDER), before_gender, after_gender);
    st.vm.parameterChanged(@intCast(c.CHIMERA_PARAM_AGE), before_age, after_age);
}

fn hostGetPitch(context: ?*anyopaque) callconv(.c) f32 {
    return c.chimera_get_pitch(ctxEngine(context));
}

fn hostSetPitch(context: ?*anyopaque, hz: f32) callconv(.c) void {
    // Manual UI pitch through the arbitration: a MIDI-owned note keeps its
    // note+bend pitch (the drag is stashed and applied when the preview next
    // takes the engine); under preview ownership or silence it applies
    // directly, as before.
    const st = ctxState(context) orelse return;
    st.vm.previewPitchChange(st.engine, hz);
}

fn hostSelectPhoneme(context: ?*anyopaque, symbol: [*c]const u8) callconv(.c) void {
    // Record the pick in the mirror (see the wrapper docs above): the
    // symbol's canonical catalog index. The shared UI now supplies the
    // canonical IPA; the engine's lookup accepts base ARPAbet here too, so
    // both spellings resolve during the protocol transition. Unknown symbols
    // are ignored — the mirror keeps the previous pick.
    const st = ctxState(context) orelse return;
    if (symbol == null) return;
    const idx = c.chimera_phoneme_index(symbol);
    if (idx < 0) return;
    // UI-originated selection output, placed after the canonical index
    // resolved and before the same-index return: the canonical IPA
    // dictionary-127 NRPN transaction leaves through the virtual source (when
    // enabled) so a DAW records the pick and recorded preview notes play
    // back with the selected phoneme. Every resolved selection emits once —
    // even a re-selection of the same phoneme (AU uiSelectPhoneme parity);
    // unknown symbols never resolve here and emit nothing, and incoming
    // pronunciation transfers apply directly with no output.
    st.vm.pronunciationSelected(idx);
    if (idx == st.selected) return; // unchanged pick: never re-articulates (AU parity)
    st.selected = idx;
    // AU selection semantics: while a voice is sounding (a MIDI note or the
    // mouse preview), the pick co-articulates into it — never a retrigger;
    // silent, it only arms the next start.
    if (c.chimera_is_started(st.engine) != 0) {
        vm.transitionToSelected(st.engine, idx);
    }
}

fn hostGetPhoneme(context: ?*anyopaque) callconv(.c) c_int {
    // The mirror the shared UI's per-frame sync adopts; -1 is out of range
    // and therefore ignored by the sync.
    const st = ctxState(context) orelse return -1;
    return st.selected;
}

fn hostStartPreview(context: ?*anyopaque, symbol: [*c]const u8, hz: f32) callconv(.c) c_int {
    // The mouse preview takes the engine through the AU's arbitration: at its
    // preview pitch (a manual pitch dragged while MIDI owned the voice is
    // honored here), with the MIDI key stack preserved for the release to
    // resume. 0 = CHIMERA_OK (the hold is held only when this succeeds). On
    // acceptance the virtual source records the started symbol's phoneme
    // snapshot before the preview note (see vm.VirtualMidi.previewStart).
    const st = ctxState(context) orelse return -1;
    if (symbol == null) return -1;
    return st.vm.previewStart(st.engine, symbol, hz);
}

fn hostStopPreview(context: ?*anyopaque) callconv(.c) void {
    // The mouse release through the same arbitration: only a preview that
    // still owns the voice acts — resuming the top held/sustained MIDI key
    // (bent pitch, current selection) or stopping when no key remains. A
    // stale release after a MIDI take-over or a panic is a no-op.
    const st = ctxState(context) orelse return;
    st.vm.previewStop(st.engine, st.selected);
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

        // The standalone virtual-MIDI destination: off by default (nothing
        // CoreMIDI exists until the UI's in-window toggle requests it),
        // unique per process, and drained on this thread every frame. Its
        // pronunciation NRPNs and notes mutate the SAME engine + HostState
        // mirror the UI uses, so a DAW can select phonemes and play this
        // window like an instrument. Declared before HostState, which holds
        // the arbitration pointer.
        var virtual_midi: vm.VirtualMidi = .{};
        virtual_midi.init();
        defer virtual_midi.deinit(); // dispose the endpoint on exit

        // Hand the engine to the shared UI through the host callbacks. The
        // context is the HostState above the wrappers: engine + the selected
        // phoneme mirror (get_phoneme), which starts at the default "AA",
        // plus the arbitration state the preview wrappers route through.
        var host_state = HostState{
            .engine = engine,
            .selected = defaultPhonemeIndex(),
            .vm = &virtual_midi,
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
            // The UI's audio status line follows this thread's stream, and
            // the virtual-MIDI control starts at its real state (off).
            ui.setAudioStatus(a, audio.ok);
            ui.setVirtualMidiStatus(a, true, virtual_midi.enabled, virtual_midi.statusText());

            while (!c.WindowShouldClose()) {
                const dt = c.GetFrameTime();
                // The shared UI's in-window toggle: consume the request, then
                // act on it (enable failure is tracked for the status line).
                if (ui.takeVirtualMidiToggle(a)) virtual_midi.toggle(engine);
                // Incoming virtual-MIDI next: the shim's queue drains into
                // the engine on this thread (the CoreMIDI callback itself
                // never touches the engine).
                virtual_midi.frame(engine, &host_state.selected);
                // Publish the ACTUAL current status — no optimistic mismatch.
                ui.setVirtualMidiStatus(a, true, virtual_midi.enabled, virtual_midi.statusText());
                // The shared UI sync mirrors the new state for the frame,
                // then audio refills.
                ui.frame(a, dt);
                refillAudio(a, engine, &audio, &virtual_midi);
            }

            // The engine goes away next: drop MIDI keys and ownership so the
            // close-time ui.cancel (stopHold -> hostStopPreview) cannot
            // resume a key into a dying engine.
            virtual_midi.engineReset();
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
