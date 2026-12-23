//! Standalone virtual-MIDI destination: the glue between the C shim
//! (gui/src/virtual_midi.c protocol/parser/queue/voice/ownership logic +
//! gui/src/virtual_midi_coremidi.c macOS CoreMIDI lifecycle) and this app's
//! engine + shared UI.
//!
//! NOT the plugin path — the Audio Unit keeps its host-driven MIDI. Off by
//! default (vm_enable runs only on the first M toggle, so "off" means no MIDI
//! client/destination exists), runtime-togglable, and fully per-process:
//! every piece of decoder/note/ownership state below lives in this struct and
//! the shim embeds the PID in the client/endpoint names, so multiple app
//! instances coexist independently.
//!
//! Thread model (binding): the CoreMIDI read proc runs on CoreMIDI's own
//! thread and only feeds packet bytes into the parser and the shim's bounded,
//! preallocated ring — it never calls the engine, allocates, or does UI/audio
//! work. Everything else runs on the GUI/main thread: the shared UI's
//! in-window toggle requests drive toggle() (main consumes them each frame
//! via ui.takeVirtualMidiToggle), frame() drains the shim's queue into the
//! engine, and statusText() feeds the control's status line through
//! ui.setVirtualMidiStatus — always the ACTUAL current state, published after
//! the drain, never an optimistic guess.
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
//! Voicing: a pronunciation NRPN transfer (CC6 dictionary + CC38 7-bit value)
//! resolves to a canonical catalog index — dictionary IPA (73) carries the
//! index itself, dictionary ARPAbet (76) the original one-letter byte — and
//! arms it in HostState.selected (the shared UI sync shows it); unknown
//! dictionaries/values do nothing but leave the selection armed. Only when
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
    /// A manual pitch dragged while MIDI owned the voice: stashed here
    /// instead of retuning the note, applied when the preview takes over.
    pending_preview_hz: ?f32 = null,
    /// Whether the CoreMIDI client/destination currently exists.
    enabled: bool = false,
    /// Set only when vm_enable failed (e.g. no CoreMIDI): the status line
    /// shows UNAVAILABLE. Cleared on a successful enable and on disable.
    enable_failed: bool = false,

    pub fn init(self: *VirtualMidi) void {
        c.vm_nrpn_init(&self.nrpn);
        c.vm_notes_init(&self.notes);
        c.vm_owner_init(&self.owner);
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

    // ------------------------------------------ preview/voice arbitration ---

    /// MCUIHost.start_preview (the UI mouse hold): the preview temporarily
    /// takes the engine at its preview pitch — a pitch dragged while MIDI
    /// owned the voice (stashed) is honored here — while the MIDI key stack
    /// is preserved untouched, so the release can resume it. 0 = taken.
    pub fn previewStart(self: *VirtualMidi, engine: *c.Chimera, symbol: [*c]const u8, hz: f32) c_int {
        if (self.pending_preview_hz) |pending| {
            _ = c.chimera_set_pitch(engine, pending); // the drag was for this preview
            self.pending_preview_hz = null;
        } else {
            _ = c.chimera_set_pitch(engine, hz); // same-value writes are no-ops
        }
        const rc = c.chimera_start(engine, symbol);
        if (rc == 0) c.vm_owner_preview_start(&self.owner);
        return rc; // failure leaves the engine and ownership untouched
    }

    /// MCUIHost.stop_preview (the UI mouse release): only a preview that
    /// still owns the voice acts — resuming the top held/sustained key
    /// (chimera_start at its bent pitch with the current selection) or
    /// stopping when no key remains. A stale release after a MIDI take-over
    /// or a panic is a no-op and leaves the real owner alone.
    pub fn previewStop(self: *VirtualMidi, engine: *c.Chimera, selected: c_int) void {
        var channel: u8 = 0;
        var note: u8 = 0;
        const has_keys = c.vm_notes_top(&self.notes, &channel, &note) != 0;
        switch (c.vm_owner_preview_stop(&self.owner, if (has_keys) 1 else 0)) {
            c.VM_OWNER_RESUME => {
                setNotePitch(engine, &self.notes, channel, note);
                startSelected(engine, selected);
            },
            c.VM_OWNER_STOP => c.chimera_stop(engine),
            else => {}, // VM_OWNER_NOOP: the preview no longer owns
        }
    }

    /// MCUIHost.set_pitch (manual UI pitch): a MIDI-owned note keeps its
    /// note+bend pitch — the drag is stashed for the preview's next take-over
    /// instead of retuning the note. Under preview ownership or silence the
    /// pitch applies directly, as before.
    pub fn previewPitchChange(self: *VirtualMidi, engine: *c.Chimera, hz: f32) void {
        if (c.vm_owner_get(&self.owner) == c.VM_OWNER_MIDI) {
            self.pending_preview_hz = hz;
            return;
        }
        self.pending_preview_hz = null;
        _ = c.chimera_set_pitch(engine, hz);
    }

    /// The engine's voice died (non-finite watchdog reset, shutdown): keys
    /// and ownership are dropped so neither a resume nor a stale mouse
    /// release can act on a dead voice. Decoders survive (message-level).
    pub fn engineReset(self: *VirtualMidi) void {
        c.vm_notes_reset(&self.notes);
        c.vm_owner_reset(&self.owner);
        self.pending_preview_hz = null;
    }

    /// CC120 all-sound-off: the AU panic semantics, applied UNCONDITIONALLY
    /// (regardless of channel or the note machine's sounding flag). Clear
    /// every key/event/bend/pedal, cancel preview ownership, drop the
    /// pending preview pitch, and reset the engine immediately. A later
    /// stale mouse release stays a no-op (owner NONE).
    fn panicAll(self: *VirtualMidi, engine: *c.Chimera) void {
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

    /// Disable with full state reset. No message can arrive while disabled,
    /// so a MIDI-owned voice must stop; a preview-owned voice keeps sounding
    /// (the mouse is still physically down and its release still lands
    /// through hostStopPreview — ownership stays PREVIEW so that release
    /// acts; the cleared key stack makes it a clean stop).
    fn toggleOff(self: *VirtualMidi, engine: ?*c.Chimera) void {
        const preview_owns = c.vm_owner_get(&self.owner) == c.VM_OWNER_PREVIEW;
        c.vm_disable();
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
                    else => {}, // unrelated CC: no standalone voicing meaning
                }
            },
            0x80 => c.vm_notes_note_off(&self.notes, channel, d1),
            0x90 => c.vm_notes_note_on(&self.notes, channel, d1, d2), // vel 0 = off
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
                    setNotePitch(engine, &self.notes, ev.channel, ev.note);
                    startSelected(engine, selected.*);
                },
                c.VM_EV_LEGATO => {
                    c.vm_owner_midi_take(&self.owner); // cancels a preview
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
};

/// The selected phoneme's canonical IPA pointer (engine-stable), or null.
fn phonemeIpa(selected: c_int) ?[*:0]const u8 {
    if (selected < 0) return null;
    const ptr = c.chimera_phoneme_ipa(@intCast(selected));
    if (ptr == null) return null;
    return @as([*:0]const u8, @ptrCast(ptr));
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
/// current dictionary stay armed. The SAME resolved index is a no-op (AU
/// parity: a repeated CC38 never re-articulates the voice).
fn applyPronunciation(engine: *c.Chimera, selected: *c_int, pron: c.vm_pronunciation) void {
    const idx: c_int = switch (pron.dictionary) {
        c.CHIMERA_NRPN_DICTIONARY_IPA => blk: {
            // Dictionary 73: the value IS the canonical index (0..count-1).
            const count: c_int = @intCast(c.chimera_phoneme_count());
            if (@as(c_int, pron.value) < count) break :blk @as(c_int, @intCast(pron.value));
            break :blk -1;
        },
        // Dictionary 76: the original one-letter byte of the first 39 entries.
        c.CHIMERA_NRPN_DICTIONARY_ARPABET => c.chimera_phoneme_index_for_arpabet_value(pron.value),
        else => -1, // unknown dictionary: nothing, selection stays
    };
    if (idx < 0) return;
    if (idx == selected.*) return; // unchanged pronunciation: no re-articulation
    selected.* = idx;
    if (c.chimera_is_started(engine) != 0) {
        transitionToSelected(engine, idx);
    }
}

comptime {
    // The dictionary constants are chimera.h's public contract; pin them so
    // a silent engine-side drift cannot decode into the wrong dictionaries.
    std.debug.assert(c.CHIMERA_NRPN_DICTIONARY_IPA == 73);
    std.debug.assert(c.CHIMERA_NRPN_DICTIONARY_ARPABET == 76);
}
