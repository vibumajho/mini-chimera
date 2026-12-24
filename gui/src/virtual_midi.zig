//! Standalone virtual-MIDI destination AND source: the glue between the C
//! shim (gui/src/virtual_midi.c protocol/parser/queue/voice/ownership/
//! output-planner logic + gui/src/virtual_midi_coremidi.c macOS CoreMIDI
//! lifecycle) and this app's engine + shared UI.
//!
//! NOT the plugin path — the Audio Unit keeps its host-driven MIDI. Off by
//! default (vm_enable runs only on the first M toggle, so "off" means no
//! MIDI client/endpoint exists), runtime-togglable, and fully per-process:
//! every piece of decoder/note/ownership/output state below lives in this
//! struct and the shim embeds the PID in the client/endpoint names, so
//! multiple app instances coexist independently.
//!
//! Thread model (binding): the CoreMIDI read proc runs on CoreMIDI's own
//! thread and only feeds packet bytes into the parser and the shim's bounded,
//! preallocated ring — it never calls the engine, allocates, or does UI/audio
//! work. Everything else runs on the GUI/main thread: the shared UI's
//! in-window toggle requests drive toggle() (main consumes them each frame
//! via ui.takeVirtualMidiToggle), frame() drains the shim's queue into the
//! engine, the output planners stage messages that poutFlush sends through
//! the shim's virtual source (vm_send), and statusText() feeds the control's
//! status line through ui.setVirtualMidiStatus — always the ACTUAL current
//! state, published after the drain, never an optimistic guess.
//!
//! Output (UI-originated only): UI-ORIGINATED accepted parameter changes
//! (hostSetParameter / the changed sides of hostSetBodyMix in main.zig) emit
//! the mapped channel-1 CCs (engine 0..11 -> CC20..31, 12..28 -> CC102..118,
//! linear across the engine range) so a DAW can record automation; every
//! accepted preview start emits the CURRENT phoneme's canonical IPA
//! dictionary-127 NRPN snapshot (resolved from the started symbol, so a
//! phoneme picked before record-arm is still recorded), then the 14-bit bend
//! of the quantized note (receivers are assumed to keep their own standard
//! ±2-semitone RPN Pitch Bend Sensitivity — none is sent), then — through a
//! ~2 ms recording-gap timestamp floor that keeps the bend ahead of the
//! note-on, which real Logic captures wrote first at the same tick — a
//! velocity-127 note-on, with exactly-once note endings on release/take-over/
//! panic/reset/disable; and every explicit UI phoneme selection
//! (hostSelectPhoneme, after its symbol resolved to a canonical catalog
//! index) emits the canonical IPA dictionary-127 NRPN transaction so a
//! recorded stream re-selects the phoneme. Every selection or snapshot is
//! the protocol's plain six-message transaction (CC99/CC98 select, CC6
//! dictionary 127, CC38 shifted payload, the trailing RPN Null pair
//! deselects). Incoming MIDI never routes through
//! the output planners, so nothing a host sends is echoed back: incoming
//! mapped CCs set the engine directly (never through the user-only host
//! wrappers) and incoming pronunciation transfers apply directly
//! (applyPronunciation) — parameters never ride NRPN, which stays
//! PRONUNCIATION-ONLY.
//!
//! Preview/voice ownership (the AU's arbitration, vm_owner_* state machine):
//! exactly one owner drives the engine's single voice — the MIDI key stack or
//! the UI mouse preview (the standalone's MCUIHost wrappers route through
//! previewStart/previewStop below; see gui/src/main.zig). A UI preview takes
//! the engine at its preview pitch while the MIDI key stack is preserved; a
//! MIDI note-on cancels the preview and takes over; while the preview owns,
//! MIDI note-offs/sustain/bend update state but their PITCH/STOP events are
//! suppressed; a preview stop only acts while preview-owned — resuming the
//! top held/sustained key (bent pitch, current selection) or stopping. A
//! manual pitch drag under MIDI ownership is stashed (pending_preview_hz)
//! instead of retuning the note, and applied when the preview next takes the
//! engine. Ownership is OUR arbitration state, never the UI's `holding` flag.
//!
//! Echo suppression (vm_pout_echo_suppress, applied before the note machine
//! in apply()): while the preview's emitted output note is outstanding, its
//! own channel-1 note-on/off returning through an external MIDI loop (a DAW
//! recording this source with MIDI-thru back to this destination) is
//! suppressed — reaching the note machine it would cancel the preview and
//! the cleanup note-off it emits would return and stop the voice mid-hold.
//! The gate self-disarms when the note ends, so recorded playback is never
//! gated; a genuine channel-1 note at exactly the emitted pitch during an
//! output-active preview is suppressed with it (accepted trade-off, see
//! virtual_midi.h).
//!
//! Voicing: a pronunciation NRPN transfer (CC6 dictionary + CC38 7-bit value)
//! resolves to a canonical catalog index — dictionary IPA (127) carries the
//! SHIFTED payload (the catalog index + 1, 1..99; the value 0 is unused/
//! invalid and never a phoneme — never AA), dictionary ARPAbet (76)
//! the original one-letter byte (unchanged) — and arms it in
//! HostState.selected (the shared UI sync shows it); unknown
//! dictionaries/values — dictionary 0 (the retired placeholder's dictionary,
//! still a harmless no-op on replay of old recordings) included — do
//! nothing but leave the selection armed. Only when
//! the engine is sounding does it co-articulate into the resolved phoneme
//! with chimera_transition (same-index is a no-op — AU parity). A MIDI
//! note-on sounds the selected phoneme at the key's pitch
//! (chimera_start, or chimera_transition for a legato overlap); note-off
//! stops, with the shared UI's quiet_for/is_started logic letting the release
//! tail render afterwards. Sustain and bend are per MIDI channel; CC120 is
//! an unconditional caller-side panic (every key cleared, preview cancelled,
//! engine reset — never event-mediated), and CC123 stays per-channel without
//! touching preview ownership.
//!
//! Toggle-off contract: no message can arrive while disabled, so a held MIDI
//! voice would ring forever — disabling resets the decoder/voice state and
//! stops a MIDI-owned voice, while a preview-owned voice keeps sounding (its
//! mouse release still lands through hostStopPreview). Re-enabling starts
//! fresh. The engine's non-finite watchdog reset and shutdown clear keys and
//! ownership so neither a resume nor a stale mouse release acts on a dead
//! voice (engineReset).

const std = @import("std");
const c = @import("c");
const ui = @import("ui.zig");

/// Drain cap per frame: the queue holds at most 255 messages, so this can
/// never starve the frame.
const max_drains_per_frame = 512;

pub const VirtualMidi = struct {
    /// 16 independent pronunciation-NRPN decoders (one per MIDI channel).
    nrpn: c.vm_nrpn = undefined,
    /// The channel-identified monophonic voice (2048 fixed (channel, note)
    /// keys, per-channel sustain/bend) plus its small event ring; events are
    /// applied right after each drained message.
    notes: c.vm_notes = undefined,
    /// Actual preview/voice ownership (the AU arbitration state machine) —
    /// never inferred from the UI's `holding` flag, which can be stale.
    owner: c.vm_owner = undefined,
    /// The channel-1 output planner state (preview note sequencer): which
    /// note is outstanding on the virtual source and its last bend.
    pout: c.vm_pout = undefined,
    /// The output planners' staging queue: vm_param_emit / vm_pout_* /
    /// vm_pron_select push complete 3-byte messages here and poutFlush
    /// sends them through the shim's virtual source immediately (main
    /// thread only).
    outq: c.vm_queue = undefined,
    /// Whether the CURRENT preview was accepted while the source existed:
    /// an already-sounding pre-enable preview stays output-inert (enabling
    /// invents no note-on; its next accepted start begins output).
    preview_output_armed: bool = false,
    /// A manual pitch dragged while MIDI owned the voice: stashed here
    /// instead of retuning the note, applied when the preview takes over.
    pending_preview_hz: ?f32 = null,
    /// Whether the CoreMIDI client/destination/source currently exist.
    enabled: bool = false,
    /// Set only when vm_enable failed (e.g. no CoreMIDI): the status line
    /// shows UNAVAILABLE. Cleared on a successful enable and on disable.
    enable_failed: bool = false,

    pub fn init(self: *VirtualMidi) void {
        c.vm_nrpn_init(&self.nrpn);
        c.vm_notes_init(&self.notes);
        c.vm_owner_init(&self.owner);
        c.vm_pout_init(&self.pout);
        c.vm_queue_init(&self.outq);
    }

    /// Tear the endpoint down (idempotent): main calls this on exit.
    pub fn deinit(self: *VirtualMidi) void {
        if (self.enabled) {
            self.toggleOff(null);
        }
    }

    /// One GUI frame: a bounded drain of the shim's queue into the engine.
    /// Toggle requests and status publication belong to the caller (main,
    /// from the shared UI's in-window control).
    pub fn frame(self: *VirtualMidi, engine: *c.Chimera, selected: *c_int) void {
        var guard: u32 = 0;
        while (guard < max_drains_per_frame) : (guard += 1) {
            var status: u8 = 0;
            var d1: u8 = 0;
            var d2: u8 = 0;
            if (c.vm_pop(&status, &d1, &d2) == 0) break;
            self.apply(engine, selected, status, d1, d2);
        }
    }

    // ------------------------------------------ preview/voice arbitration + output ---

    /// Drain the output planners' staging queue through the shim's virtual
    /// source, one complete 3-byte packet per message. Send failures (the
    /// source disappeared) drop the message; the planners' exactly-once
    /// state has already advanced either way.
    fn poutFlush(self: *VirtualMidi) void {
        while (true) {
            var status: u8 = 0;
            var d1: u8 = 0;
            var d2: u8 = 0;
            if (c.vm_queue_pop(&self.outq, &status, &d1, &d2) == 0) break;
            _ = c.vm_send(status, d1, d2);
        }
    }

    /// End the preview's output note exactly once (note-off, then bend
    /// center) and send it while the source still exists.
    fn poutStopFlush(self: *VirtualMidi) void {
        _ = c.vm_pout_preview_stop(&self.pout, &self.outq);
        self.poutFlush();
    }

    /// MCUIHost.start_preview (the UI mouse hold): the preview temporarily
    /// takes the engine at its preview pitch — a pitch dragged while MIDI
    /// owned the voice (stashed) is honored here — while the MIDI key stack
    /// is preserved untouched, so the release can resume it. 0 = taken.
    /// On acceptance the output transaction begins in two flushed phases:
    /// (1) the CURRENT phoneme's canonical IPA dictionary-127 NRPN snapshot
    /// (vm_pron_select: the protocol's plain six-message transaction) —
    /// chimera_phoneme_index on the very
    /// symbol this start sounded, never a separate mirror, with the
    /// selection and articulation untouched (the engine already started
    /// above) — plus the 14-bit bend of the quantized note (no RPN setup:
    /// receivers keep their own standard ±2-semitone Pitch Bend
    /// Sensitivity), all flushed as one batch; (2) only when the pitch is
    /// representable, a ~2 ms recording gap (vm_recording_gap — a packet
    /// timestamp floor, not a sleep: local audio never waits) so the DAW
    /// cannot record the note-on BEFORE its bend at the same tick (real
    /// Logic captures reordered same-tick ON/BEND), then the note-on. A
    /// normal start requests one gap. The snapshot makes each recording
    /// self-contained even when the phoneme was picked before record-arm:
    /// replaying from any receiver state applies it before the note and
    /// before every later recorded selection. The snapshot stages even
    /// when the accepted pitch is unrepresentable (it is selection state,
    /// not a note); only the note output is withheld then.
    pub fn previewStart(self: *VirtualMidi, engine: *c.Chimera, symbol: [*c]const u8, hz: f32) c_int {
        if (self.pending_preview_hz) |pending| {
            _ = c.chimera_set_pitch(engine, pending); // the drag was for this preview
            self.pending_preview_hz = null;
        } else {
            _ = c.chimera_set_pitch(engine, hz); // same-value writes are no-ops
        }
        const rc = c.chimera_start(engine, symbol);
        if (rc == 0) {
            c.vm_owner_preview_start(&self.owner);
            // Output arms only for a preview accepted while the source
            // exists; the accepted (engine-held) pitch drives the note math.
            self.preview_output_armed = self.enabled;
            if (self.preview_output_armed) {
                const accepted = c.chimera_get_pitch(engine);
                // Self-contained recording: the repeated-start cleanup plus
                // the current phoneme's canonical IPA dictionary-127 NRPN
                // snapshot. The index resolves from the symbol passed to
                // THIS start (chimera_phoneme_index — what actually
                // sounds), so a phoneme selected before record-arm is
                // recorded at the first preview start; an unresolvable
                // symbol stages no NRPN at all.
                const index = c.chimera_phoneme_index(symbol);
                _ = c.vm_pout_preview_stage_phoneme(&self.pout, &self.outq, index);
                // The 14-bit bend of the quantized note (receivers keep
                // their own standard ±2-semitone RPN Pitch Bend
                // Sensitivity — none is sent here), with the quantized
                // note filled for the note-on.
                var note: u8 = 0;
                const pitch = c.vm_pout_preview_stage_pitch(&self.pout, &self.outq, accepted, &note);
                self.poutFlush();
                // The snapshot and bend are on the wire. A timestamped
                // recording gap keeps the DAW from recording the note-on
                // BEFORE its bend at the same tick — requested ONLY when a
                // bend (and therefore a note-on) actually went out.
                if (pitch != 0)
                    c.vm_recording_gap(c.VM_RECORDING_GAP_US);
                // The note-on alone, after its bend — nothing when the
                // accepted pitch is unrepresentable.
                if (pitch != 0)
                    c.vm_pout_preview_stage_note(&self.pout, &self.outq, note);
                self.poutFlush();
                if (c.vm_pout_active(&self.pout) == 0)
                    reportPreviewBoundary(accepted);
            }
        }
        return rc; // failure leaves the engine and ownership untouched
    }

    /// MCUIHost.stop_preview (the UI mouse release): only a preview that
    /// still owns the voice acts — resuming the top held/sustained key
    /// (chimera_start at its bent pitch with the current selection) or
    /// stopping when no key remains. A stale release after a MIDI take-over
    /// or a panic is a no-op and emits nothing.
    pub fn previewStop(self: *VirtualMidi, engine: *c.Chimera, selected: c_int) void {
        var channel: u8 = 0;
        var note: u8 = 0;
        const has_keys = c.vm_notes_top(&self.notes, &channel, &note) != 0;
        switch (c.vm_owner_preview_stop(&self.owner, if (has_keys) 1 else 0)) {
            c.VM_OWNER_RESUME => {
                // The resumed key takes over: the preview's output note
                // ends once before the key sounds.
                self.preview_output_armed = false;
                self.poutStopFlush();
                setNotePitch(engine, &self.notes, channel, note);
                startSelected(engine, selected);
            },
            c.VM_OWNER_STOP => {
                // Normal release: note-off once, then bend center.
                self.preview_output_armed = false;
                self.poutStopFlush();
                c.chimera_stop(engine);
            },
            else => {}, // VM_OWNER_NOOP: the preview no longer owns
        }
    }

    /// MCUIHost.set_pitch (manual UI pitch): a MIDI-owned note keeps its
    /// note+bend pitch — the drag is stashed for the preview's next take-over
    /// instead of retuning the note. Under preview ownership or silence the
    /// pitch applies directly, as before — and, for an output-armed preview,
    /// live edits flow to the sequencer: bend-only updates on the same note,
    /// end+restart when the nearest note changes, a clean ending when the
    /// pitch leaves the representable range and a fresh start when it
    /// re-enters (each reported once at the boundary).
    pub fn previewPitchChange(self: *VirtualMidi, engine: *c.Chimera, hz: f32) void {
        if (c.vm_owner_get(&self.owner) == c.VM_OWNER_MIDI) {
            self.pending_preview_hz = hz;
            return;
        }
        self.pending_preview_hz = null;
        _ = c.chimera_set_pitch(engine, hz);
        if (self.enabled and self.preview_output_armed) {
            const was_active = c.vm_pout_active(&self.pout) != 0;
            const accepted = c.chimera_get_pitch(engine);
            _ = c.vm_pout_preview_pitch(&self.pout, &self.outq, accepted);
            self.poutFlush();
            if (was_active and c.vm_pout_active(&self.pout) == 0)
                reportPreviewBoundary(accepted); // crossed out of the range once
        }
    }

    /// The engine's voice died (non-finite watchdog reset, shutdown): keys
    /// and ownership are dropped so neither a resume nor a stale mouse
    /// release can act on a dead voice, and the output note ends once while
    /// the source still exists. Decoders survive (message-level).
    pub fn engineReset(self: *VirtualMidi) void {
        self.preview_output_armed = false;
        self.poutStopFlush();
        c.vm_notes_reset(&self.notes);
        c.vm_owner_reset(&self.owner);
        self.pending_preview_hz = null;
    }

    /// CC120 all-sound-off: the AU panic semantics, applied UNCONDITIONALLY
    /// (regardless of channel or the note machine's sounding flag). Clear
    /// every key/event/bend/pedal, cancel preview ownership, drop the
    /// pending preview pitch, end the preview's output note once, and reset
    /// the engine immediately. A later stale mouse release stays a no-op
    /// (owner NONE).
    fn panicAll(self: *VirtualMidi, engine: *c.Chimera) void {
        self.preview_output_armed = false;
        self.poutStopFlush();
        c.vm_notes_reset(&self.notes);
        c.vm_owner_panic(&self.owner);
        self.pending_preview_hz = null;
        c.chimera_reset(engine);
    }

    // ------------------------------------------------- toggle/status/apply ---

    /// Enable/disable the destination: the shared UI's in-window toggle
    /// (main consumes ui.takeVirtualMidiToggle and calls this). Enable
    /// failure is tracked for statusText's UNAVAILABLE state.
    pub fn toggle(self: *VirtualMidi, engine: *c.Chimera) void {
        if (self.enabled) {
            self.toggleOff(engine);
        } else if (c.vm_enable() != 0) {
            self.enabled = true;
            self.enable_failed = false;
            // Fresh output state: an already-sounding local preview (started
            // while disabled) invents no note-on — its next accepted start
            // and its eventual release stay output-inert until then.
            c.vm_pout_init(&self.pout);
            c.vm_queue_init(&self.outq);
            self.preview_output_armed = false;
            if (endpointName()) |name| {
                std.debug.print("virtual MIDI: {s}\n", .{name});
            }
        } else {
            self.enable_failed = true;
            std.debug.print("virtual MIDI: CoreMIDI destination unavailable\n", .{});
        }
    }

    /// The ACTUAL current state for the shared UI's status line: the unique
    /// endpoint name while enabled, UNAVAILABLE after a failed enable
    /// attempt, else OFF. The endpoint slice points at the shim's static
    /// storage (process-lifetime); the literals are process-lifetime too —
    /// no dangling pointers in either case.
    pub fn statusText(self: *const VirtualMidi) []const u8 {
        if (self.enabled) {
            if (endpointName()) |name| return name;
            return "OFF"; // defensive: enabled but unnamed
        }
        if (self.enable_failed) return "UNAVAILABLE";
        return "OFF";
    }

    /// Disable with full state reset. The active preview's output note is
    /// cleaned up BEFORE the source is disposed (toggle-off and process
    /// exit both come through here), so the note-off lands while it can
    /// still be sent. No message can arrive while disabled, so a MIDI-owned
    /// voice must stop; a preview-owned voice keeps sounding (the mouse is
    /// still physically down and its release still lands through
    /// hostStopPreview — ownership stays PREVIEW so that release acts; the
    /// cleared key stack makes it a clean stop).
    fn toggleOff(self: *VirtualMidi, engine: ?*c.Chimera) void {
        self.preview_output_armed = false;
        self.poutStopFlush(); // active-preview cleanup before disposal
        const preview_owns = c.vm_owner_get(&self.owner) == c.VM_OWNER_PREVIEW;
        c.vm_disable();
        c.vm_pout_reset(&self.pout); // nothing can be outstanding now
        c.vm_queue_reset(&self.outq); // staged output can no longer be sent
        c.vm_notes_reset(&self.notes);
        c.vm_nrpn_init(&self.nrpn);
        self.pending_preview_hz = null;
        self.enable_failed = false;
        if (!preview_owns) {
            c.vm_owner_reset(&self.owner);
            if (engine) |e| {
                if (c.chimera_is_started(e) != 0) c.chimera_stop(e);
            }
        }
        self.enabled = false;
    }

    /// The unique endpoint name while the shim is enabled (its static
    /// process-lifetime storage), else null.
    fn endpointName() ?[]const u8 {
        const name = c.vm_endpoint_name();
        if (name == null) return null;
        return std.mem.span(@as([*:0]const u8, @ptrCast(name)));
    }

    /// Apply one drained message. NRPN bookkeeping CCs route to the channel
    /// decoders; the voicing CCs route to the note machine (per MIDI
    /// channel); everything else is dropped (the parser only enqueues note
    /// off/on, CC and pitch bend).
    fn apply(
        self: *VirtualMidi,
        engine: *c.Chimera,
        selected: *c_int,
        status: u8,
        d1: u8,
        d2: u8,
    ) void {
        const channel = status & 0x0F;
        switch (status & 0xF0) {
            0xB0 => {
                // Pronunciation first: the channel decoders are independent
                // and unrelated CCs leave them untouched.
                var pron: c.vm_pronunciation = undefined;
                if (c.vm_nrpn_feed(&self.nrpn, status, d1, d2, &pron) != 0) {
                    applyPronunciation(engine, selected, pron);
                    return; // data-entry CCs carry no voicing meaning
                }
                switch (d1) {
                    64 => c.vm_notes_sustain(&self.notes, channel, d2),
                    // CC120 is an unconditional panic, never event-mediated:
                    // a preview owned without a prior MIDI voice would never
                    // produce a PANIC event from the note machine, and panic
                    // must not depend on one. CC123 stays per-channel
                    // and never cancels a preview.
                    120 => self.panicAll(engine),
                    123 => c.vm_notes_all_notes_off(&self.notes, channel),
                    else => {
                        // A mapped parameter CC (20..31 / 102..118) applies to
                        // the same engine DIRECTLY — never through the
                        // user-only host wrappers, so nothing echoes back out
                        // — and the NRPN decoders treat it as an unrelated CC
                        // (checked in the C tests), so pronunciation is
                        // undisturbed. Unmapped CCs keep no voicing meaning.
                        const param = c.vm_param_from_cc(@as(c_int, d1));
                        if (param >= 0)
                            applyIncomingParam(engine, @intCast(param), d2);
                    },
                }
            },
            // Note messages pass the echo-suppression gate FIRST: while the
            // preview's emitted output note is outstanding, its own
            // channel-1 note-on/off returning through an external MIDI loop
            // (a DAW track whose input is this source and whose MIDI-thru
            // output is this destination) must NOT reach the note machine —
            // applying it fires VM_EV_START (a take-over that cancels the
            // preview) and the cleanup note-off that take-over then emits
            // returns and stops the voice mid-hold. vm_pout_echo_suppress is
            // pure and self-disarming: it gates only while pout.active, so
            // recorded playback into the standalone (nothing outstanding) is
            // never gated, and it touches nothing but (channel 1, the
            // emitted note) — every other channel/note and ALL CC/bend
            // traffic passes unchanged, and no output behavior changes.
            //
            // Accepted trade-off (documented in virtual_midi.h): a GENUINE
            // channel-1 note at exactly the emitted pitch during an
            // output-active preview is indistinguishable from the echo and
            // is suppressed too — the preview keeps the voice at that pitch
            // instead of a destructive retrigger/kill, and the note applies
            // again the moment the emitted note ends.
            0x80 => {
                if (c.vm_pout_echo_suppress(&self.pout, status, d1) == 0)
                    c.vm_notes_note_off(&self.notes, channel, d1);
            },
            0x90 => {
                if (c.vm_pout_echo_suppress(&self.pout, status, d1) == 0)
                    c.vm_notes_note_on(&self.notes, channel, d1, d2); // vel 0 = off (same 0x90 gate shape)
            },
            0xE0 => c.vm_notes_pitch_bend(&self.notes, channel, d1, d2),
            // Defensive (the parser only ever enqueues these four kinds):
            // skip the event drain, nothing mutated.
            else => return,
        }
        self.drainNoteEvents(engine, selected);
    }

    /// Apply the voice machine's events under the ownership rules: a MIDI
    /// key take-over cancels a preview; PITCH/STOP never reach the engine
    /// while the preview owns it (the key state itself is already updated).
    fn drainNoteEvents(
        self: *VirtualMidi,
        engine: *c.Chimera,
        selected: *c_int,
    ) void {
        while (true) {
            const ev = c.vm_notes_pop_event(&self.notes);
            switch (ev.kind) {
                c.VM_EV_NONE => return,
                c.VM_EV_START => {
                    c.vm_owner_midi_take(&self.owner); // cancels a preview
                    // The take-over ends the preview's output note once (no
                    // echo: the incoming key's own note is never sent out).
                    self.preview_output_armed = false;
                    self.poutStopFlush();
                    setNotePitch(engine, &self.notes, ev.channel, ev.note);
                    startSelected(engine, selected.*);
                },
                c.VM_EV_LEGATO => {
                    c.vm_owner_midi_take(&self.owner); // cancels a preview
                    self.preview_output_armed = false;
                    self.poutStopFlush(); // same exactly-once take-over cleanup
                    setNotePitch(engine, &self.notes, ev.channel, ev.note);
                    transitionToSelected(engine, selected.*);
                },
                c.VM_EV_PITCH => {
                    // Under preview ownership the voice keeps its preview
                    // pitch; the key state was updated for the resume.
                    if (c.vm_owner_get(&self.owner) == c.VM_OWNER_MIDI) {
                        setNotePitch(engine, &self.notes, ev.channel, ev.note);
                    }
                },
                c.VM_EV_STOP => {
                    // Only the key stack's own voice stops; a preview-owned
                    // voice keeps sounding (the release path handles it).
                    // Applying the STOP empties the stack: ownership returns
                    // to NONE, so a later manual pitch edit applies directly
                    // instead of being stashed for a preview.
                    if (c.vm_owner_get(&self.owner) == c.VM_OWNER_MIDI) {
                        c.vm_owner_midi_stop(&self.owner);
                        c.chimera_stop(engine);
                    }
                },
                else => return, // unknown kind: defensive
            }
        }
    }

    /// A UI-originated accepted engine-parameter change (hostSetParameter in
    /// main.zig, and each changed side of hostSetBodyMix): emit the mapped
    /// channel-1 CC so a DAW can record automation. `before`/`after` are the
    /// engine-held values around the write — only an actual change emits
    /// (same-value writes, rejections and no-op clamps stay silent). The
    /// encoded byte spans the engine's range linearly. Incoming mapped CCs
    /// never route here, so nothing echoes.
    pub fn parameterChanged(self: *VirtualMidi, param: u8, before: f32, after: f32) void {
        if (!self.enabled or after == before) return;
        var min: f32 = 0;
        var max: f32 = 0;
        c.chimera_parameter_range(@intCast(param), &min, &max);
        c.vm_param_emit(&self.outq, @as(c_int, param), c.vm_param_encode(min, max, after));
        self.poutFlush();
    }

    /// An explicit UI phoneme selection (hostSelectPhoneme in main.zig,
    /// called AFTER the symbol resolved to a canonical catalog index and
    /// BEFORE the same-index no-rearticulation return): emit the canonical
    /// IPA dictionary-127 NRPN transaction (vm_pron_select — the protocol's
    /// plain six-message exchange with the SHIFTED payload, catalog
    /// index + 1) through the
    /// virtual source so a DAW records the pick and recorded preview notes
    /// play back with the selected phoneme. Every resolved selection emits
    /// the full transaction exactly once — including a re-selection of the
    /// SAME index (AU uiSelectPhoneme parity; the no-rearticulation rule is
    /// the caller's engine handling, not an output rule). Incoming
    /// pronunciation transfers apply directly (applyPronunciation) and never
    /// route here, so nothing echoes.
    pub fn pronunciationSelected(self: *VirtualMidi, index: c_int) void {
        if (!self.enabled) return;
        _ = c.vm_pron_select(&self.outq, index);
        self.poutFlush();
    }
};

/// The selected phoneme's canonical IPA pointer (engine-stable), or null.
fn phonemeIpa(selected: c_int) ?[*:0]const u8 {
    if (selected < 0) return null;
    const ptr = c.chimera_phoneme_ipa(@intCast(selected));
    if (ptr == null) return null;
    return @as([*:0]const u8, @ptrCast(ptr));
}

/// The unrepresentable-pitch boundary, reported to the user exactly once
/// per crossing: an accepted preview whose pitch cannot be represented as
/// note 0..127 plus a ±2-semitone bend keeps its local sound but sends no
/// NOTE — this explains why nothing (or only the phoneme snapshot a start
/// stages) is recorded as a note.
fn reportPreviewBoundary(hz: f32) void {
    std.debug.print(
        "virtual MIDI: preview pitch {d:.2} Hz is outside the representable note 0..127 / bend +-2 semitone range — local preview only, no note sent\n",
        .{hz},
    );
}

fn startSelected(engine: *c.Chimera, selected: c_int) void {
    const ipa = phonemeIpa(selected) orelse return;
    _ = c.chimera_start(engine, ipa);
}

/// UI-selection semantics (shared with main.zig's select_phoneme wrapper):
/// co-articulate the sounding voice into the picked phoneme — never a
/// retrigger; a silent engine just arms the next start.
pub fn transitionToSelected(engine: *c.Chimera, selected: c_int) void {
    const ipa = phonemeIpa(selected) orelse return;
    _ = c.chimera_transition(engine, ipa);
}

/// The sounding key's pitch: MIDI note number with the KEY's channel bend
/// applied. The shared UI's pitch display follows through hostSetPitch.
fn setNotePitch(engine: *c.Chimera, notes: *const c.vm_notes, channel: u8, note: u8) void {
    const semitones = c.vm_notes_bend_semitones(notes, channel);
    const hz = ui.midiToHz(@as(i32, note)) * std.math.pow(f32, 2.0, semitones / 12.0);
    _ = c.chimera_set_pitch(engine, hz);
}

/// A completed NRPN transfer (dictionary + 7-bit value): resolve it to the
/// canonical catalog index, mirror it for the shared UI sync, and — only
/// when a voice is sounding — co-articulate into it. Unknown dictionaries
/// and out-of-range/unknown values do NOTHING while the selection and the
/// current dictionary stay armed. The unused zero values (a CC38 value 0
/// under either dictionary) and any unknown dictionary — dictionary 0 (the
/// retired placeholder's CC6 value, still arriving from old recordings'
/// placeholder transactions on replay) included — are deliberate NO-OPs:
/// they change no selected phoneme, engine articulation, mirror, owner or
/// output. The SAME resolved index is a no-op (AU parity: a repeated CC38
/// never re-articulates the voice). Incoming transfers apply directly and
/// emit nothing (pronunciationSelected is the UI-selection output path
/// only; echoing would double-record).
fn applyPronunciation(engine: *c.Chimera, selected: *c_int, pron: c.vm_pronunciation) void {
    const idx: c_int = switch (pron.dictionary) {
        c.CHIMERA_NRPN_DICTIONARY_IPA => blk: {
            // Dictionary 127: the SHIFTED payload — the canonical index + 1
            // (the actual payload values 1..count). Value 0 is unused/
            // invalid and never a phoneme: it must never resolve to AA
            // (index 0). Values beyond the catalog resolve to nothing.
            if (pron.value == 0) break :blk -1;
            const count: c_int = @intCast(c.chimera_phoneme_count());
            if (@as(c_int, pron.value) <= count)
                break :blk @as(c_int, @intCast(pron.value)) - 1;
            break :blk -1;
        },
        // Dictionary 76: the original one-letter byte of the first 39
        // entries (unchanged by the shift). Value 0 is no byte in the
        // table, so it never maps — never to AA either.
        c.CHIMERA_NRPN_DICTIONARY_ARPABET => c.chimera_phoneme_index_for_arpabet_value(pron.value),
        else => -1, // unknown dictionary — dictionary 0 (the retired
                    // placeholder's) included: nothing, selection stays
    };
    if (idx < 0) return;
    if (idx == selected.*) return; // unchanged pronunciation: no re-articulation
    selected.* = idx;
    if (c.chimera_is_started(engine) != 0) {
        transitionToSelected(engine, idx);
    }
}

/// An incoming mapped parameter CC (20..31 / 102..118): decode through the
/// engine's own range and set the engine directly. NO output emission (the
/// sender already holds this CC — echoing it would double-record) and no
/// pronunciation side effects beyond the decoder's own semantics.
fn applyIncomingParam(engine: *c.Chimera, param: u8, cc: u8) void {
    var min: f32 = 0;
    var max: f32 = 0;
    c.chimera_parameter_range(@intCast(param), &min, &max);
    _ = c.chimera_set_parameter(engine, @intCast(param), c.vm_param_decode(min, max, cc));
}

comptime {
    // The dictionary constants are chimera.h's public contract; pin them so
    // a silent engine-side drift cannot decode into the wrong dictionaries.
    std.debug.assert(c.CHIMERA_NRPN_DICTIONARY_IPA == 127);
    std.debug.assert(c.CHIMERA_NRPN_DICTIONARY_ARPABET == 76);
    // The CC output mapping's fixed bounds (virtual_midi.c): the low band
    // ends at engine index 11 / CC31 and the high band covers the rest of
    // the 29 parameters up to CC118.
    std.debug.assert(c.CHIMERA_PARAM_COUNT == 29);
}
