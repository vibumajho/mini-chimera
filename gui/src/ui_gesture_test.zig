// SPDX-License-Identifier: MIT
// Copyright (c) 2026 mini-chimera-nrpn-poc contributors
//
// UI gesture-bracket regression test (gui/src/ui.zig): ONE grid-slider
// engagement is ONE MCUIHost.parameter_gesture bracket that begins at the
// mouse-DOWN (Apple TN2104), not at the first changed value. The contract
// (ChimeraUI.h "grid sliders"): a valid slider press begins the gesture
// BEFORE GuiSlider runs and before any set_parameter — so a DAW captures the
// pre-drag value — every further changed value flows INSIDE that bracket,
// and release / mcui_cancel ends it exactly once. A press and release
// without a changed value emits an empty begin/end bracket (no value
// events); repeated changed frames must never close and reopen the bracket.
//
// The test drives the REAL App's gesture state machine over a recording
// MCUIHost stand-in (every host callback served in-process), calling the
// gesture functions at the same points drawControls does: pressSlider
// replicates the press-origin block's mouse-down begin (its !owned and
// slider-rect guards live there), sliderFrame replicates the per-frame
// slider wiring line-for-line (prev mirror read, drag overwrite,
// changed-value reaction), releaseSlider replicates the button-up end
// block, and ui.cancel replicates mcui_cancel. drawControls itself is NOT
// executed (headless test, no window/GL/input); if the state machine ever
// moves the begin edge off the press, reverts to repeated edges, or a
// release stops pairing, these exact ordered event streams fail.
//
// Run: zig build test-ui-gesture

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

const CheckError = error{CheckFailed};

var g_checks: u32 = 0;

fn check(ok: bool, comptime what: []const u8) CheckError!void {
    g_checks += 1;
    if (!ok) {
        std.debug.print("FAIL: {s}\n", .{what});
        return error.CheckFailed;
    }
    std.debug.print("ok: {s}\n", .{what});
}

/// One host-visible event, in send order: a parameter_gesture edge or a
/// set_parameter value. The single ordered log is what proves "begin at the
/// press, then all values inside one bracket, then one end" against a
/// flattened or reordered interleaving.
const Event = union(enum) {
    gesture: struct { parameter: c_int, phase: c_int },
    set: struct { parameter: c_int, value: f32 },
};

var g_events: [128]Event = undefined;
var g_event_count: usize = 0;

/// The host's optimistic parameter mirror (ChimeraUI.h contract: a host
/// updates its get_parameter mirror when set_parameter enqueues).
var g_mirror: [c.CHIMERA_PARAM_COUNT]f32 = @splat(0);

fn resetLogs() void {
    g_event_count = 0;
}

// ------------------------------------------------------- MCUIHost stand-in

fn stubGetParameter(ctx: ?*anyopaque, parameter: c_int) callconv(.c) f32 {
    _ = ctx;
    return g_mirror[@intCast(parameter)];
}

fn stubSetParameter(ctx: ?*anyopaque, parameter: c_int, value: f32) callconv(.c) void {
    _ = ctx;
    g_events[g_event_count] = .{ .set = .{ .parameter = parameter, .value = value } };
    g_event_count += 1;
    g_mirror[@intCast(parameter)] = value; // optimistic host mirror
}

fn stubParameterGesture(ctx: ?*anyopaque, parameter: c_int, phase: c_int) callconv(.c) void {
    _ = ctx;
    g_events[g_event_count] = .{ .gesture = .{ .parameter = parameter, .phase = phase } };
    g_event_count += 1;
}

fn stubSetBodyMix(ctx: ?*anyopaque, gender: f32, age: f32) callconv(.c) void {
    _ = ctx;
    _ = gender;
    _ = age;
}

fn stubGetPitch(ctx: ?*anyopaque) callconv(.c) f32 {
    _ = ctx;
    return 112;
}

fn stubSetPitch(ctx: ?*anyopaque, hz: f32) callconv(.c) void {
    _ = ctx;
    _ = hz;
}

fn stubSelectPhoneme(ctx: ?*anyopaque, symbol: [*c]const u8) callconv(.c) void {
    _ = ctx;
    _ = symbol;
}

fn stubGetPhoneme(ctx: ?*anyopaque) callconv(.c) c_int {
    _ = ctx;
    return 0;
}

fn stubStartPreview(ctx: ?*anyopaque, symbol: [*c]const u8, hz: f32) callconv(.c) c_int {
    _ = ctx;
    _ = symbol;
    _ = hz;
    return 0;
}

fn stubStopPreview(ctx: ?*anyopaque) callconv(.c) void {
    _ = ctx;
}

fn stubIsStarted(ctx: ?*anyopaque) callconv(.c) c_int {
    _ = ctx;
    return 0;
}

fn stubBuildHead(ctx: ?*anyopaque, out: [*c]c.ChimeraHead) callconv(.c) c_int {
    _ = ctx;
    if (out) |head| head.* = std.mem.zeroes(c.ChimeraHead);
    return 0;
}

/// The recording host stand-in (context is allowed to be null; see the
/// Host.fromC contract in gui/src/ui.zig).
fn recordingHost() c.MCUIHost {
    return .{
        .context = null,
        .get_parameter = stubGetParameter,
        .set_parameter = stubSetParameter,
        .set_body_mix = stubSetBodyMix,
        .get_pitch = stubGetPitch,
        .set_pitch = stubSetPitch,
        .select_phoneme = stubSelectPhoneme,
        .get_phoneme = stubGetPhoneme,
        .start_preview = stubStartPreview,
        .stop_preview = stubStopPreview,
        .is_started = stubIsStarted,
        .build_head = stubBuildHead,
        .parameter_gesture = stubParameterGesture,
    };
}

// ------------------------------------------------- drawControls call shims

/// The ChimeraParameter index the gesture hook receives (ui.zig paramIdx).
fn paramIdx(pi: usize) c_int {
    return @intCast(pi);
}

/// The valid slider mouse-down (TN2104): drawControls' press-origin block
/// begins the bracket at a fresh left press inside a slider's rect — the
/// first thing the frame does, before GuiSlider and before any
/// set_parameter. Its validity guards (no popup/capture/editor owning the
/// gesture, press inside the slider rect) live in that block; this shim
/// represents the begin call itself.
fn pressSlider(app: *ui.App, pi: usize) void {
    app.continuousGestureBegin(pi);
}

/// One drawControls slider frame (gui/src/ui.zig, slider grid): the mirror
/// value is read before the control, the GuiSlider drag overwrites it
/// through its pointer, and a changed value is forwarded to the host — with
/// the same-parameter idempotent begin call keeping the press bracket open
/// (a no-op while the engagement is tracked).
fn sliderFrame(app: *ui.App, pi: usize, slider_wrote: f32) void {
    const prev = app.params[pi];
    app.params[pi] = slider_wrote;
    if (app.params[pi] != prev) {
        app.continuousGestureBegin(pi);
        app.host.set_parameter(app.host.context, paramIdx(pi), app.params[pi]);
    }
}

/// The slider-grid release frame (ui.zig drawControls end block): with the
/// button up, a tracked bracket ends exactly once — including the empty
/// bracket a no-change press opened.
fn releaseSlider(app: *ui.App) void {
    if (app.gesture_param != null) app.endContinuousGesture();
}

/// Assert the recorded stream is EXACTLY the expected ordered events.
fn checkEvents(expected: []const Event, comptime what: []const u8) CheckError!void {
    if (g_event_count != expected.len) {
        std.debug.print("FAIL: {s} (recorded {d} events, expected {d}):\n", .{
            what, g_event_count, expected.len,
        });
        for (g_events[0..g_event_count]) |e| printEvent(e);
        return error.CheckFailed;
    }
    for (expected, 0..) |want, i| {
        if (!std.meta.eql(g_events[i], want)) {
            std.debug.print("FAIL: {s} (event {d} mismatch):\n", .{ what, i });
            for (g_events[0..g_event_count]) |e| printEvent(e);
            return error.CheckFailed;
        }
    }
    g_checks += 1;
    std.debug.print("ok: {s}\n", .{what});
}

fn printEvent(e: Event) void {
    switch (e) {
        .gesture => |g| std.debug.print("  gesture(parameter={d}, phase={d})\n", .{ g.parameter, g.phase }),
        .set => |s| std.debug.print("  set(parameter={d}, value={d})\n", .{ s.parameter, s.value }),
    }
}

fn begin(pi: usize) Event {
    return .{ .gesture = .{ .parameter = paramIdx(pi), .phase = 0 } };
}

fn end(pi: usize) Event {
    return .{ .gesture = .{ .parameter = paramIdx(pi), .phase = 1 } };
}

fn setParam(pi: usize, value: f32) Event {
    return .{ .set = .{ .parameter = paramIdx(pi), .value = value } };
}

// ------------------------------------------------------------------ proofs

/// THE TN2104 regression: the bracket begins at the PRESS — before the
/// first changed value exists — and the whole engagement of four changed
/// values stays inside it; release ends it exactly once.
fn proofPressBeginsBeforeFirstValue(app: *ui.App, pi: usize) CheckError!void {
    resetLogs();

    pressSlider(app, pi); // mouse-down inside the slider
    try check(app.gesture_param != null and app.gesture_param.? == pi, "the mouse-down tracks the bracket immediately");
    try checkEvents(&[_]Event{begin(pi)}, "begin is emitted at the press, BEFORE any value event");

    sliderFrame(app, pi, 0.25); // stays inside the same bracket
    sliderFrame(app, pi, 0.5);
    sliderFrame(app, pi, 0.75);
    sliderFrame(app, pi, 1.0);
    try check(app.gesture_param != null and app.gesture_param.? == pi, "the engagement still tracks its bracket after repeated changed frames");

    releaseSlider(app); // the button-up frame ends it

    try checkEvents(&[_]Event{
        begin(pi),
        setParam(pi, 0.25),
        setParam(pi, 0.5),
        setParam(pi, 0.75),
        setParam(pi, 1.0),
        end(pi),
    }, "one press, four changed values, ONE end — the exact ordered stream");
    try check(app.gesture_param == null, "release cleared the tracking");
}

/// A press and release without a changed value emits an empty begin/end
/// bracket and no value events (nothing for the host to record undo state
/// from); a release without any press emits nothing.
fn proofNoChangePressReleaseEmptyBracket(app: *ui.App, pi: usize) CheckError!void {
    resetLogs();

    pressSlider(app, pi);
    releaseSlider(app);
    try checkEvents(&[_]Event{ begin(pi), end(pi) }, "a no-change press/release emits an EMPTY bracket");
    try check(app.gesture_param == null, "the empty bracket closed cleanly");

    resetLogs();
    releaseSlider(app);
    try check(app.gesture_param == null, "an untracked release stays untracked");
    try checkEvents(&[_]Event{}, "a release without a press emits nothing");
}

/// mcui_cancel (ui.cancel) mid-engagement ends the bracket exactly once; a
/// changed frame arriving after a cancel re-opens a bracket (the value is
/// never forwarded unbracketed); a fresh press afterwards gets its own
/// complete bracket.
fn proofCancelEndsOnceAndRebrackets(app: *ui.App, pi: usize) CheckError!void {
    resetLogs();

    pressSlider(app, pi); // mouse-down: begins
    ui.cancel(app); // the view loses the screen / is interrupted

    try checkEvents(&[_]Event{ begin(pi), end(pi) }, "cancel closed the press bracket exactly once");
    try check(app.gesture_param == null, "cancel cleared the tracking");

    // A held drag that survives a cancel (host-side interruption): the next
    // changed value re-opens a bracket rather than flowing unbracketed.
    resetLogs();
    const salvage = app.params[pi] + 0.25;
    sliderFrame(app, pi, salvage);
    releaseSlider(app);
    try checkEvents(&[_]Event{
        begin(pi),
        setParam(pi, salvage),
        end(pi),
    }, "a changed frame after a cancel re-brackets instead of leaking");

    // The ordinary user path after a cancel: a fresh press brackets its own
    // engagement end to end.
    resetLogs();
    pressSlider(app, pi);
    const fresh1 = app.params[pi] + 0.1;
    sliderFrame(app, pi, fresh1);
    const fresh2 = app.params[pi] + 0.1;
    sliderFrame(app, pi, fresh2);
    try check(app.gesture_param != null and app.gesture_param.? == pi, "a fresh engagement tracks again after cancel");
    releaseSlider(app);
    try checkEvents(&[_]Event{
        begin(pi),
        setParam(pi, fresh1),
        setParam(pi, fresh2),
        end(pi),
    }, "the post-cancel press is its own begin/values/end");
}

/// The single-capture leak guard: a second parameter's capture closes the
/// first parameter's leftover bracket before opening its own (each
/// parameter keeps its own begin/end pairing). One mouse cannot press two
/// sliders at once, so this path is defensive only.
fn proofSecondParameterReplacesFirst(app: *ui.App, glide: usize, pressure: usize) CheckError!void {
    resetLogs();

    pressSlider(app, glide); // begins glide's bracket
    const glide_val = app.params[glide] + 0.25;
    sliderFrame(app, glide, glide_val);
    pressSlider(app, pressure); // a different capture takes over

    try check(app.gesture_param != null and app.gesture_param.? == pressure, "the newest capture owns the tracking");
    const pressure_val = app.params[pressure] + 0.5;
    sliderFrame(app, pressure, pressure_val);
    releaseSlider(app);
    try checkEvents(&[_]Event{
        begin(glide),
        setParam(glide, glide_val),
        end(glide),
        begin(pressure),
        setParam(pressure, pressure_val),
        end(pressure),
    }, "a second parameter's capture closed the first bracket before opening its own");
}

pub fn main() !void {
    const app = blk: {
        const host = recordingHost();
        break :blk ui.create(&host) catch |err| {
            std.debug.print("ui-gesture: ui.create failed: {any}\n", .{err});
            return err;
        };
    };
    defer ui.destroy(app);

    const glide: usize = @intCast(c.CHIMERA_PARAM_GLIDE);
    const pressure: usize = @intCast(c.CHIMERA_PARAM_PRESSURE);
    std.debug.print("ui-gesture: glide index {d}, pressure index {d}\n", .{ glide, pressure });

    proofPressBeginsBeforeFirstValue(app, glide) catch return error.CheckFailed;
    proofNoChangePressReleaseEmptyBracket(app, glide) catch return error.CheckFailed;
    proofCancelEndsOnceAndRebrackets(app, glide) catch return error.CheckFailed;
    proofSecondParameterReplacesFirst(app, glide, pressure) catch return error.CheckFailed;

    std.debug.print("ui-gesture: all proofs passed ({d} checks)\n", .{g_checks});
}
