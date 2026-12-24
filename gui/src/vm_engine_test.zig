//! VirtualMidi <-> engine integration test for the standalone's virtual-MIDI
//! echo suppression AND the preview-start pronunciation snapshot
//! (gui/src/virtual_midi.zig + gui/src/virtual_midi.c): the REAL
//! arbitration/apply path driving a REAL engine instance and asserting
//! rendered audio — not the C note machine alone.
//!
//! No window, audio device or CoreMIDI client is created: build.zig links a
//! recorder stand-in (gui/tests/vm_engine_test_shim.c) INSTEAD of the real
//! CoreMIDI shim, so vm_send captures every message the output planners
//! stage into a bounded in-process log and vm_recording_gap requests are
//! counted with their positions (asserted by proofs (d)/(e)) while nothing
//! leaves the process. Incoming destination traffic is fed exactly
//! where the CoreMIDI read proc delivers it — vm_parser_bytes into the
//! shim's shared queue (the same call MIDIReadProc_vm makes for each
//! packet) — and drained with VirtualMidi.frame, then rendered with
//! chimera_render at the shared UI's refill cadence (ui.refill_frames), the
//! way main.zig's refillAudio renders.
//!
//! Proofs:
//!   (a) an ordinary channel-1 piano-roll note-on with no preview starts
//!       the engine (VM_OWNER_MIDI) and renders nonzero samples; the
//!       note-off stops it and the release tail decays (bounded);
//!   (b) an output-armed preview keeps sounding after its matching emitted
//!       note-on AND note-off are returned through an external MIDI loop:
//!       the voice stays preview-owned, is_started stays set, audio keeps
//!       rendering, no key is created and no take-over cleanup is emitted —
//!       the exact regression vm_pout_echo_suppress prevents;
//!   (c) later playback of that same recorded note still starts once the
//!       preview has ended: the gate self-disarmed (nothing outstanding);
//!   (d) an output-armed accepted preview start records the CURRENT
//!       phoneme's canonical IPA dictionary-127 NRPN snapshot BEFORE the
//!       bend and the note-on — the exact recorded order — and the snapshot
//!       resolves the very SYMBOL the preview started with
//!       (chimera_phoneme_index on it), leaving the selection mirror and
//!       articulation untouched; the snapshot is the protocol's plain
//!       six-message transaction (no placeholder), no RPN Pitch Bend
//!       Sensitivity setup is sent (receivers are assumed to keep their own
//!       standard ±2 range), and exactly ONE recording gap is requested per
//!       normal start, after the flushed snapshot + bend batch (a DAW that
//!       reorders same-tick ON/BEND keeps the bend ahead of the note-on);
//!   (e) the replay regression: a phoneme (A) selected before record-arm
//!       records nothing at the pick, is captured by the first preview
//!       start's snapshot, and replaying the whole recorded A->B->C stream
//!       from a foreign standalone state D applies A BEFORE anything
//!       sounds, then the recorded B and C selections in order — the
//!       D->B->C initial-pronunciation bug is gone; every recorded
//!       transaction is the protocol's plain six-message exchange (no
//!       placeholder); the capture requests one gap per preview start and
//!       the replay requests none;
//!   (f) the unused-zero no-op contract at the resolver: a CC38 value 0
//!       under the IPA dictionary (unused/invalid, never a phoneme) and any
//!       unknown dictionary — the retired placeholder's dictionary 0 /
//!       value 0 pair, still arriving from old recordings on replay,
//!       included — change no selected phoneme, engine
//!       articulation, mirror, owner or output — silent they arm nothing
//!       (value 0 never resolves to AA), and while a MIDI voice sounds
//!       they neither re-articulate it nor touch its ownership.
//!
//! Run: zig build test-vm-engine

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");
const vm = @import("virtual_midi.zig");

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

/// The recorder stand-in's log (gui/tests/vm_engine_test_shim.c): every
/// message poutFlush sent through the virtual source, in send order.
extern fn vm_test_send_clear() void;
extern fn vm_test_send_count() u32;
extern fn vm_test_send_get(i: u32, status: *u8, d1: *u8, d2: *u8) c_int;

/// The recorder stand-in's recording-gap log: each vm_recording_gap request
/// with the send-log length at the moment it was requested.
extern fn vm_test_gap_count() u32;
extern fn vm_test_gap_at(n: u32, pos: *u32) c_int;

/// One recorded output message.
const Msg = struct { status: u8, d1: u8, d2: u8 };

/// Assert the recorder's i-th message is exactly (status, d1, d2).
fn checkSent(i: u32, status: u8, d1: u8, d2: u8, comptime what: []const u8) CheckError!void {
    var s: u8 = 0;
    var a: u8 = 0;
    var b: u8 = 0;
    const ok = vm_test_send_get(i, &s, &a, &b) != 0 and s == status and a == d1 and b == d2;
    try check(ok, what);
}

/// Assert the n-th gap request landed when exactly `pos` messages had been
/// sent — the gap sits directly after the flushed snapshot + bend batch
/// (cleanup + snapshot + bend) and before the note-on.
fn checkGapPos(n: u32, pos: u32, comptime what: []const u8) CheckError!void {
    var got: u32 = 0;
    const ok = vm_test_gap_at(n, &got) != 0 and got == pos;
    try check(ok, what);
}

/// The CoreMIDI read proc's exact delivery path: one complete MIDI1 message
/// parsed into the shim's shared queue (vm_parser_bytes, as MIDIReadProc_vm
/// does for each packet's bytes).
fn deliver(parser: *c.vm_parser, status: u8, d1: u8, d2: u8) void {
    var bytes = [3]u8{ status, d1, d2 };
    c.vm_parser_bytes(parser, c.vm_queue_shared(), &bytes, 3);
}

const Rendered = struct { rc: c_int, peak: f32 };

/// One refill-sized render (the shared UI's refill cadence) with the
/// buffer's peak magnitude.
fn renderPeak(engine: *c.Chimera) Rendered {
    var buf: [ui.refill_frames]f32 = @splat(0);
    const rc = c.chimera_render(engine, &buf, ui.refill_frames);
    var peak: f32 = 0;
    for (buf) |s| {
        const mag = @abs(s);
        if (mag > peak) peak = mag;
    }
    return .{ .rc = rc, .peak = peak };
}

/// Render up to max_blocks refill-sized blocks; true when any block peaks
/// above threshold (the voice is audibly sounding).
fn soundWithin(engine: *c.Chimera, max_blocks: usize, threshold: f32) bool {
    var i: usize = 0;
    while (i < max_blocks) : (i += 1) {
        const r = renderPeak(engine);
        if (r.rc < 0) return false; // non-finite: not a sounding voice
        if (r.peak > threshold) return true;
    }
    return false;
}

/// Render up to max_blocks refill-sized blocks; true once a block peaks
/// below threshold (the voice has decayed away).
fn decaysWithin(engine: *c.Chimera, max_blocks: usize, threshold: f32) bool {
    var i: usize = 0;
    while (i < max_blocks) : (i += 1) {
        if (renderPeak(engine).peak < threshold) return true;
    }
    return false;
}

// ~12 s of audio in refill-sized blocks: the bounded release-tail budget.
const tail_blocks = 12 * c.CHIMERA_SAMPLE_RATE / ui.refill_frames;

/// (a) An ordinary channel-1 piano-roll note with no preview: the note-on
/// starts the engine and renders nonzero samples; the note-off stops it and
/// the release tail decays.
fn proofOrdinaryNote(
    engine: *c.Chimera,
    vmp: *vm.VirtualMidi,
    selected: *c_int,
    parser: *c.vm_parser,
) CheckError!void {
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_NONE, "(a) starts silent (owner NONE)");
    try check(c.vm_pout_active(&vmp.pout) == 0, "(a) no output note outstanding (output never armed)");

    deliver(parser, 0x90, 60, 100);
    vmp.frame(engine, selected);
    try check(c.chimera_is_started(engine) != 0, "(a) the channel-1 note-on starts the engine");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_MIDI, "(a) the key stack owns the voice");
    try check(soundWithin(engine, 5, 1e-3), "(a) the engine renders nonzero samples while the note sounds");

    deliver(parser, 0x80, 60, 0);
    vmp.frame(engine, selected);
    try check(c.chimera_is_started(engine) == 0, "(a) the note-off stops the engine");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_NONE, "(a) ownership returned to NONE");
    try check(decaysWithin(engine, tail_blocks, 1e-4), "(a) the release tail decays to silence (bounded)");
}

/// (b) An output-armed preview survives its own echoed note-on AND
/// note-off: the voice stays preview-owned and keeps rendering.
fn proofPreviewSurvivesEcho(
    engine: *c.Chimera,
    vmp: *vm.VirtualMidi,
    selected: *c_int,
    parser: *c.vm_parser,
) CheckError!void {
    // Arm output without CoreMIDI: the shim is the recorder stand-in, so
    // the staged messages are captured in-process while the planners' state
    // advances exactly as in the app (nothing reaches CoreMIDI).
    vmp.enabled = true;
    const ipa = c.chimera_phoneme_ipa(@intCast(selected.*));
    try check(ipa != null, "(b) the selected phoneme resolves to a canonical IPA");
    const rc = vmp.previewStart(engine, ipa, ui.midiToHz(ui.pitch_default_midi));
    try check(rc == 0, "(b) the preview start is accepted");
    try check(c.chimera_is_started(engine) != 0, "(b) the preview sounds");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_PREVIEW, "(b) the preview owns the voice");
    try check(vmp.preview_output_armed, "(b) the output is armed (virtual MIDI on)");
    try check(c.vm_pout_active(&vmp.pout) != 0, "(b) the preview emitted an output note");
    const note = vmp.pout.note;
    try check(soundWithin(engine, 5, 1e-3), "(b) the preview renders nonzero samples");

    // The emitted note-on returns through the external loop.
    deliver(parser, 0x90, note, 127);
    vmp.frame(engine, selected);
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_PREVIEW, "(b) the echoed note-on did NOT take over (echo gate)");
    try check(c.chimera_is_started(engine) != 0, "(b) the preview still sounds after the echoed note-on");
    try check(c.vm_pout_active(&vmp.pout) != 0, "(b) no take-over cleanup was emitted (note still outstanding)");
    try check(c.vm_notes_top(&vmp.notes, null, null) == 0, "(b) the echo created no key");
    try check(soundWithin(engine, 5, 1e-3), "(b) audio keeps rendering after the echoed note-on");

    // The emitted cleanup note-off returns too.
    deliver(parser, 0x80, note, 0);
    vmp.frame(engine, selected);
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_PREVIEW, "(b) the echoed note-off did NOT stop the voice (echo gate)");
    try check(c.chimera_is_started(engine) != 0, "(b) the preview still sounds after the echoed note-off");
    try check(c.vm_pout_active(&vmp.pout) != 0, "(b) the output note is still outstanding");
    try check(soundWithin(engine, 5, 1e-3), "(b) audio keeps rendering after the echoed note-off");

    // The REAL mouse release ends the preview exactly once.
    vmp.previewStop(engine, selected.*);
    try check(c.chimera_is_started(engine) == 0, "(b) the real release stops the preview");
    try check(c.vm_pout_active(&vmp.pout) == 0, "(b) the output note ended exactly once at the release");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_NONE, "(b) ownership returned to NONE");
    try check(!vmp.preview_output_armed, "(b) the output disarmed at the release");
}

/// (c) Later playback of the recorded preview note still starts: the gate
/// self-disarmed when the preview's note ended.
fn proofRecordedPlaybackStarts(
    engine: *c.Chimera,
    vmp: *vm.VirtualMidi,
    selected: *c_int,
    parser: *c.vm_parser,
) CheckError!void {
    // The note the preview last emitted (A2's note 45): exactly what a
    // recorded stream replays into the destination.
    const note = vmp.pout.note;
    try check(note == 45, "(c) the recorded note is the preview's emitted pitch (A2)");
    try check(c.vm_pout_active(&vmp.pout) == 0, "(c) nothing outstanding before playback (gate disarmed)");

    deliver(parser, 0x90, note, 127);
    vmp.frame(engine, selected);
    try check(c.chimera_is_started(engine) != 0, "(c) playback of the recorded note starts the engine");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_MIDI, "(c) the playback note owns the voice");
    try check(soundWithin(engine, 5, 1e-3), "(c) playback renders nonzero samples");

    deliver(parser, 0x80, note, 0);
    vmp.frame(engine, selected);
    try check(c.chimera_is_started(engine) == 0, "(c) the playback note-off stops the engine");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_NONE, "(c) ownership returned to NONE");
}

/// (d) An output-armed accepted preview start records the CURRENT phoneme's
/// canonical IPA dictionary-127 NRPN snapshot BEFORE the bend and the
/// note-on — the exact order a DAW captures — and the snapshot
/// follows the SYMBOL the preview started with (chimera_phoneme_index on
/// it), leaving the selection mirror and articulation untouched. The
/// snapshot is the protocol's plain six-message transaction (no
/// placeholder), and NO RPN Pitch Bend Sensitivity setup is sent:
/// receivers are assumed to keep their own standard ±2-semitone range.
fn proofPreviewStartSnapshotOrder(
    engine: *c.Chimera,
    vmp: *vm.VirtualMidi,
    selected: *c_int,
) CheckError!void {
    try check(vmp.enabled, "(d) the output is armed (virtual MIDI on)");
    try check(c.vm_pout_active(&vmp.pout) == 0, "(d) nothing outstanding before the start");
    const mirror_before = selected.*;
    vm_test_send_clear();

    // A symbol DIFFERENT from the selection mirror: the snapshot must
    // resolve the symbol itself, not read a separate mirror.
    const idx = c.chimera_phoneme_index("EH");
    try check(idx >= 0, "(d) EH resolves to a canonical catalog index");
    const shifted: u8 = @intCast(idx + 1); // the SHIFTED IPA payload (index + 1)
    const ipa = c.chimera_phoneme_ipa(@intCast(idx));
    try check(ipa != null, "(d) EH resolves to a canonical IPA");

    const rc = vmp.previewStart(engine, ipa, 440.0);
    try check(rc == 0, "(d) the preview start is accepted");
    try check(vm_test_send_count() == 8, "(d) exactly the 8-message start transaction was sent");

    // The snapshot: the protocol's plain six-message transaction (no
    // placeholder).
    try checkSent(0, 0xB0, 99, 0, "(d) 1 NRPN MSB — parameter 0");
    try checkSent(1, 0xB0, 98, 0, "(d) 2 NRPN LSB — the pronunciation selection 0/0");
    try checkSent(2, 0xB0, 6, 127, "(d) 3 dictionary: IPA (127)");
    try checkSent(3, 0xB0, 38, shifted, "(d) 4 the SHIFTED payload (index+1) applies the started symbol");
    try checkSent(4, 0xB0, 101, 127, "(d) 5 RPN Null MSB");
    try checkSent(5, 0xB0, 100, 127, "(d) 6 RPN Null LSB");
    // The bend (NO RPN sensitivity setup) and the note-on, after the gap.
    try checkSent(6, 0xE0, 0x00, 0x40, "(d) 7 bend 8192 (A4 lands on note 69) — no sensitivity setup precedes it");
    try checkSent(7, 0x90, 69, 127, "(d) 8 note-on velocity 127 — the snapshot and bend went first");

    try check(c.vm_pout_active(&vmp.pout) != 0, "(d) the preview emitted its output note");
    try check(selected.* == mirror_before, "(d) the selection mirror is untouched by the snapshot");
    try check(vm_test_gap_count() == 1, "(d) exactly the one recording gap of a normal start");
    try checkGapPos(0, 7, "(d) the gap sits after the flushed snapshot + bend (6+1), before the note-on");

    // The real mouse release ends the preview exactly once.
    vmp.previewStop(engine, selected.*);
    try check(vm_test_send_count() == 10, "(d) the release ends the note once (note-off + center bend)");
    try check(vm_test_gap_count() == 1, "(d) the release requests no gap");
    try check(c.vm_pout_active(&vmp.pout) == 0, "(d) the output note ended");
}

/// (e) The replay regression: a phoneme (A) selected BEFORE record-arm
/// records nothing at the pick, is captured by the first preview start's
/// snapshot, and replaying the whole recorded A->B->C stream from a foreign
/// standalone state D applies A BEFORE anything sounds, then the recorded B
/// and C selections in order — the D->B->C bug is gone. Every recorded
/// transaction is the protocol's plain six-message exchange (no
/// placeholder). The capture requests one gap per preview start (after the
/// flushed snapshot + bend, before the note-on) and the replay requests
/// none.
fn proofReplayAppliesInitialPhoneme(
    engine: *c.Chimera,
    vmp: *vm.VirtualMidi,
    selected: *c_int,
    parser: *c.vm_parser,
) CheckError!void {
    const idx_a = c.chimera_phoneme_index("AA");
    const idx_b = c.chimera_phoneme_index("AH");
    const idx_c = c.chimera_phoneme_index("IY");
    const idx_d = c.chimera_phoneme_index("EH");
    try check(idx_a >= 0 and idx_b >= 0 and idx_c >= 0 and idx_d >= 0, "(e) AA/AH/IY/EH resolve to canonical indices");

    // Start from an empty recorder: proof (d) left its start transaction and
    // release cleanup in the log, and the pre-arm premise below asserts the
    // DISABLED selection records NOTHING.
    vm_test_send_clear();

    // Pre-arm: the user picks A while virtual MIDI is OFF — the explicit
    // selection output is gated, so nothing is recorded (the premise of the
    // regression). The mirror arms it for what sounds locally.
    vmp.enabled = false;
    vmp.pronunciationSelected(idx_a);
    try check(vm_test_send_count() == 0, "(e) the pre-arm selection records nothing");
    selected.* = idx_a;

    // Record: the preview notes plus the explicit B and C picks — the
    // exact A->B->C flow. The host wrapper's live selection semantics
    // (mirror + co-articulation while sounding) are emulated around each
    // explicit pick; only the OUTPUT stream matters for the replay.
    vmp.enabled = true;
    vm_test_send_clear();
    const ipa_a = c.chimera_phoneme_ipa(@intCast(idx_a));
    const ipa_b = c.chimera_phoneme_ipa(@intCast(idx_b));
    const ipa_c = c.chimera_phoneme_ipa(@intCast(idx_c));
    try check(ipa_a != null and ipa_b != null and ipa_c != null, "(e) A/B/C resolve to canonical IPA");

    try check(vmp.previewStart(engine, ipa_a, 440.0) == 0, "(e) the A preview starts");
    vmp.pronunciationSelected(idx_b);
    if (c.chimera_is_started(engine) != 0) vm.transitionToSelected(engine, idx_b);
    selected.* = idx_b;
    try check(vmp.previewStart(engine, ipa_b, 880.0) == 0, "(e) the B preview starts");
    vmp.pronunciationSelected(idx_c);
    if (c.chimera_is_started(engine) != 0) vm.transitionToSelected(engine, idx_c);
    selected.* = idx_c;
    try check(vmp.previewStart(engine, ipa_c, 220.0) == 0, "(e) the C preview starts");
    vmp.previewStop(engine, selected.*);

    const total = vm_test_send_count();
    try check(total == 42, "(e) the recording holds exactly the A/B/C preview + selection stream (every transaction the plain six-message exchange)");
    try check(vm_test_gap_count() == 3, "(e) exactly one recording gap per preview start (the explicit selections request none)");
    // Gap positions: each start requests its gap after the flushed snapshot
    // + bend batch and before the note-on (A: snapshot 6 + bend 1 = 7; B:
    // the two outputs before it sent 14 messages, its cleanup + snapshot +
    // bend add 9; C: 30 prior + 2 + 6 + 1).
    try checkGapPos(0, 7, "(e) A's gap sits after its snapshot + bend");
    try checkGapPos(1, 23, "(e) B's gap sits after its cleanup + snapshot + bend");
    try checkGapPos(2, 39, "(e) C's gap sits after its cleanup + snapshot + bend");

    // Copy the recording, then reset the standalone to a foreign state D:
    // the mirror, decoder and engine are whatever a fresh replay-time
    // standalone happens to hold.
    var recording: [42]Msg = undefined;
    for (0..total) |i| {
        var s: u8 = 0;
        var a: u8 = 0;
        var b: u8 = 0;
        if (vm_test_send_get(@intCast(i), &s, &a, &b) == 0) return error.CheckFailed;
        recording[i] = .{ .status = s, .d1 = a, .d2 = b };
    }
    selected.* = idx_d;
    c.chimera_reset(engine);
    c.vm_nrpn_init(&vmp.nrpn);
    vm_test_send_clear();
    try check(c.chimera_is_started(engine) == 0, "(e) the replay-time standalone starts silent");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_NONE, "(e) no preview owns the voice");
    try check(c.vm_pout_active(&vmp.pout) == 0, "(e) no output note outstanding at replay time");
    try check(selected.* == idx_d, "(e) the replay-time selection is the foreign D");

    // Replay: the DAW plays the recording into the destination one message
    // at a time, exactly as the read proc delivers it. Recorded stream
    // layout: A's start 0..7 (snapshot 0..5, bend 6, on 7), B's pick 8..13,
    // B's start 14..23 (off 14, center 15, snapshot 16..21, bend 22, on
    // 23), C's pick 24..29, C's start 30..39 (off 30, center 31, snapshot
    // 32..37, bend 38, on 39), the release 40..41.
    for (recording, 0..) |m, i| {
        deliver(parser, m.status, m.d1, m.d2);
        vmp.frame(engine, selected);
        switch (i) {
            3 => {
                try check(selected.* == idx_a, "(e) the recorded snapshot applies A first (D replaced)");
                try check(c.chimera_is_started(engine) == 0, "(e) A is applied BEFORE any note sounds");
            },
            7 => {
                try check(c.chimera_is_started(engine) != 0, "(e) the recorded A note starts the engine");
                try check(soundWithin(engine, 5, 1e-3), "(e) A sounds at the recorded pitch");
            },
            11 => try check(selected.* == idx_b, "(e) the recorded B selection applies after A"),
            14 => try check(c.chimera_is_started(engine) == 0, "(e) the B preview's recorded cleanup ends the A note"),
            19 => try check(selected.* == idx_b, "(e) the B preview start's snapshot re-selects B"),
            23 => try check(c.chimera_is_started(engine) != 0, "(e) the recorded B note sounds"),
            27 => try check(selected.* == idx_c, "(e) the recorded C selection applies after B"),
            35 => try check(selected.* == idx_c, "(e) the C preview start's snapshot re-selects C"),
            39 => try check(c.chimera_is_started(engine) != 0, "(e) the recorded C note sounds"),
            else => {},
        }
    }
    try check(selected.* == idx_c, "(e) the replay ends on the last recorded selection C");
    try check(c.chimera_is_started(engine) == 0, "(e) the recorded release ends the C note");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_NONE, "(e) ownership returned to NONE after the replay");
    try check(vm_test_send_count() == 0, "(e) the replay echoes nothing back out");
    try check(vm_test_gap_count() == 0, "(e) the replay requests no gaps (the log was cleared before it; inbound traffic never re-emits)");
}

/// (f) The unused-zero no-op contract at the resolver, replay-shaped: a
/// CC38 value 0 under the IPA dictionary (unused/invalid, never a phoneme)
/// and any unknown dictionary — the retired placeholder's dictionary 0 /
/// value 0 pair, still arriving from old recordings on replay, included —
/// change NO selected phoneme, engine articulation, mirror, owner or
/// output — silent they arm nothing (value 0 never resolves to AA), and
/// while a MIDI voice sounds they neither re-articulate it nor touch its
/// ownership or the output note.
fn proofNullSelectionIsNoOp(
    engine: *c.Chimera,
    vmp: *vm.VirtualMidi,
    selected: *c_int,
    parser: *c.vm_parser,
) CheckError!void {
    // Proof (e) left the mirror on C (a nonzero index): a zero payload that
    // wrongly resolved to AA (index 0) would be caught by the mirror checks.
    const before = selected.*;
    try check(before > 0, "(f) the mirror sits on a nonzero index (a zero->AA leak cannot hide)");
    try check(c.chimera_is_started(engine) == 0, "(f) the engine starts silent");

    // The retired placeholder's exact pair: dictionary 0, value 0 (an
    // unknown dictionary today; old recordings still carry it).
    deliver(parser, 0xB0, 99, 0);
    deliver(parser, 0xB0, 98, 0);
    deliver(parser, 0xB0, 6, 0);
    deliver(parser, 0xB0, 38, 0);
    vmp.frame(engine, selected);
    try check(selected.* == before, "(f) the retired placeholder pair (dictionary 0 / value 0) changes no mirror while silent");
    try check(c.chimera_is_started(engine) == 0, "(f) the retired placeholder pair starts nothing while silent");

    // Value 0 under the IPA dictionary is unused/invalid, never a
    // phoneme — it must not resolve to AA (index 0).
    deliver(parser, 0xB0, 99, 0);
    deliver(parser, 0xB0, 98, 0);
    deliver(parser, 0xB0, 6, 127);
    deliver(parser, 0xB0, 38, 0);
    vmp.frame(engine, selected);
    try check(selected.* == before, "(f) IPA value 0 (unused/invalid) resolves to nothing — never AA");
    try check(c.chimera_is_started(engine) == 0, "(f) the unused zero payload articulates nothing");

    // While a voice sounds: the zero/unknown pairs must not re-articulate
    // it, take it over, or touch the output state.
    deliver(parser, 0x90, 60, 100);
    vmp.frame(engine, selected);
    try check(c.chimera_is_started(engine) != 0, "(f) the MIDI note sounds");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_MIDI, "(f) the key stack owns the voice");
    deliver(parser, 0xB0, 99, 0);
    deliver(parser, 0xB0, 98, 0);
    deliver(parser, 0xB0, 6, 0);
    deliver(parser, 0xB0, 38, 0);
    vmp.frame(engine, selected);
    try check(selected.* == before, "(f) the retired placeholder pair changes no mirror while sounding");
    try check(c.chimera_is_started(engine) != 0, "(f) the sounding voice is untouched (no re-articulation)");
    try check(c.vm_owner_get(&vmp.owner) == c.VM_OWNER_MIDI, "(f) ownership untouched by the zero/unknown payload");
    try check(c.vm_pout_active(&vmp.pout) == 0, "(f) output untouched (no note emitted by the zero/unknown payload)");

    deliver(parser, 0x80, 60, 0);
    vmp.frame(engine, selected);
    try check(c.chimera_is_started(engine) == 0, "(f) the note-off still stops the voice afterwards");
}

pub fn main() !void {
    const created = c.chimera_create();
    if (created == null) {
        std.debug.print("vm-engine integration: chimera_create failed\n", .{});
        return error.ChimeraInitFailed;
    }
    const engine: *c.Chimera = created.?;
    defer c.chimera_destroy(created);

    var vmp: vm.VirtualMidi = .{};
    vmp.init();
    defer vmp.deinit();

    c.vm_queue_init(c.vm_queue_shared());
    var parser: c.vm_parser = undefined;
    c.vm_parser_init(&parser);

    var selected: c_int = blk: {
        const idx = c.chimera_phoneme_index("AA");
        break :blk if (idx < 0) 0 else idx;
    };

    std.debug.print(
        "vm-engine integration: sample rate {d} Hz, refill {d} frames, selected index {d}\n",
        .{ @as(usize, c.CHIMERA_SAMPLE_RATE), ui.refill_frames, selected },
    );

    proofOrdinaryNote(engine, &vmp, &selected, &parser) catch return error.CheckFailed;
    proofPreviewSurvivesEcho(engine, &vmp, &selected, &parser) catch return error.CheckFailed;
    proofRecordedPlaybackStarts(engine, &vmp, &selected, &parser) catch return error.CheckFailed;
    proofPreviewStartSnapshotOrder(engine, &vmp, &selected) catch return error.CheckFailed;
    proofReplayAppliesInitialPhoneme(engine, &vmp, &selected, &parser) catch return error.CheckFailed;
    proofNullSelectionIsNoOp(engine, &vmp, &selected, &parser) catch return error.CheckFailed;

    std.debug.print("vm-engine integration: all proofs passed ({d} checks)\n", .{g_checks});
}
