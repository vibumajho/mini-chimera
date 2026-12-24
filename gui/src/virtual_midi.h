/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Standalone virtual-MIDI destination: the pure protocol/voicing/parser logic
 * and the macOS CoreMIDI shim API for gui/src/main.zig. NOT the plugin path —
 * the Audio Unit keeps its host-driven MIDI; nothing here is linked into
 * plugin-ui.
 *
 * The platform-free layers share this header (gui/src/virtual_midi.c):
 *   - vm_nrpn_*    the pronunciation NRPN decoder (pure, deterministic): the
 *     restored dictionary/value protocol (CC6 dictionary, CC38 7-bit phoneme
 *     value), 16 independent channel decoders.
 *   - vm_notes_*   the monophonic MIDI voice state (pure, deterministic):
 *     channel-identified keys with global last-note priority, per-channel
 *     CC64 sustain, CC120/123 panic and pitch bend. Emits bounded queued
 *     events; the caller (gui/src/virtual_midi.zig) maps them to
 *     chimera_start/transition/stop/reset + set_pitch on the GUI/main thread.
 *   - vm_parser_*  the legacy MIDI 1 byte-stream assembler (pure): fed raw
 *     packet bytes in any fragmentation, it keeps running status, partial
 *     messages and sysex skips across calls.
 *   - vm_queue_*   the bounded preallocated SPSC message ring shared by the
 *     CoreMIDI read proc (producer) and the GUI main loop (consumer).
 *   - vm_param_*, vm_pout_* and vm_pron_*  the channel-1 OUTPUT planners
 *     (pure): the fixed engine-parameter -> CC automation mapping, the
 *     preview note sequencer (RPN bend range, quantized note + 14-bit bend,
 *     exactly-once note endings) and the pronunciation selection NRPN
 *     transaction. Planners only stage complete 3-byte messages into a
 *     caller vm_queue; the caller sends them through the shim's virtual
 *     source. Incoming MIDI never reaches these functions, so nothing a
 *     host sends is ever echoed back out.
 * The shim (gui/src/virtual_midi_coremidi.c) adds the client/destination/
 * source lifecycle and resets the parser/queue on enable/disable; on
 * non-macOS builds it compiles to stubs that never enable, so "off" means
 * no MIDI client/endpoint exists anywhere.
 *
 * Thread model (binding): the CoreMIDI read proc runs on CoreMIDI's own
 * thread and ONLY feeds packet bytes into the parser and its preallocated
 * queue — it never calls the engine, allocates, or touches the UI/audio. The
 * GUI main thread owns the engine and drains the queue once per frame. The
 * parser/queue state is per-process static shim state (one destination and
 * one source per process), so multiple app instances stay independent.
 */
#ifndef VIRTUAL_MIDI_H
#define VIRTUAL_MIDI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------- pronunciation NRPN ---
 *
 * Restored protocol (identical to the Swift/AU contract): NRPN 0/0 selects
 * the parameter — CC99 (NRPN MSB) = 0, then CC98 (NRPN LSB) = 0 — then CC6
 * carries the DICTIONARY and CC38 the 7-bit phoneme VALUE. The armed
 * dictionary PERSISTS across repeated CC38 values (successive transfers
 * without a fresh CC6) until a new CC6 re-arms it — replacing the dictionary
 * even when the value is unknown — a fresh NRPN selection opens, a foreign
 * NRPN/RPN selection takes over, or a completed RPN Null (CC101=127 +
 * CC100=127, either order) deselects. The Null merely deselects afterwards
 * and is NOT a terminator. Unrelated CCs do not disturb the state. A CC38
 * with no armed dictionary does nothing.
 *
 * Whether a (dictionary, value) pair is KNOWN is the resolver's job (the
 * dictionaries are chimera.h's CHIMERA_NRPN_DICTIONARY_IPA = 127 — the value is
 * the SHIFTED payload, the canonical catalog index + 1 (1..99), with the value
 * 0 unused/invalid and never a phoneme — and CHIMERA_NRPN_DICTIONARY_ARPABET
 * = 76 — the value is the original one-letter byte of the first 39 entries,
 * unchanged): this decoder reports every completed transfer, so unknown pairs
 * do nothing at the resolver while the selection and current dictionary stay
 * in place. Dictionary 0 — the retired placeholder transaction's CC6 value —
 * is just an unknown dictionary now, so recordings made by older builds that
 * still carry the placeholder pair (dictionary 0 / value 0) replay as
 * DELIBERATE NO-OPs: they change no selected phoneme, no engine articulation,
 * no mirror, no owner and no output. The same protects a CC38 value 0 under
 * the IPA dictionary: an unused value, never a phoneme — it must never map
 * to index 0 (AA). */

#define VM_NRPN_CHANNELS 16

typedef struct {
    uint8_t dictionary; /* the armed CC6 dictionary for this transfer */
    uint8_t value;      /* the CC38 7-bit phoneme value */
} vm_pronunciation;

/* One channel's decoder state (plain bytes; zero-initialized is valid). */
typedef struct {
    uint8_t nrpn_msb_zero; /* CC99 seen with value 0 for the open selection */
    uint8_t active;        /* NRPN 0/0 completed: the selection is ours */
    uint8_t dict_armed;    /* a CC6 dictionary is armed under the selection */
    uint8_t dictionary;    /* the armed CC6 value */
    uint8_t null_msb;      /* in-flight RPN Null half (CC101=127) */
    uint8_t null_lsb;      /* in-flight RPN Null half (CC100=127) */
} vm_nrpn_ch;

typedef struct {
    vm_nrpn_ch ch[VM_NRPN_CHANNELS];
} vm_nrpn;

void vm_nrpn_init(vm_nrpn *nr);

/* Feed one complete 3-byte channel message; the channel nibble of `status`
 * selects the independent decoder. Returns 1 and fills *out exactly when a
 * CC38 under an active NRPN 0/0 selection completes a transfer with the
 * armed dictionary; else 0 (out untouched). Non-CC statuses are ignored. */
int vm_nrpn_feed(vm_nrpn *nr, uint8_t status, uint8_t controller, uint8_t value,
                 vm_pronunciation *out);

/* ------------------------------------------------------ monophonic voice ---
 *
 * Channel-identified keys: every (channel, note) pair owns one of the
 * VM_NOTES_SLOTS fixed slots, so the same pitch on two channels is two
 * independent keys and no held note is ever dropped. Voicing itself is the
 * single monophonic engine voice with GLOBAL last-note priority: the
 * highest-press-order active key sounds. A note-on over a sounding voice is
 * LEGATO (co-articulated, chimera_transition territory) unless it re-presses
 * the currently sounding key (RETRIGGER: chimera_start territory); a note-off
 * that reveals the next key is a pitch change only. CC64 sustain, pitch bend
 * and CC123 all-notes-off are PER CHANNEL, as MIDI requires; a removal that
 * changes the global top reveals it. CC120 all-sound-off is NOT event-
 * mediated: it is an unconditional caller-side panic (clear the whole key
 * state, cancel preview ownership, reset the engine) — a pure note event
 * would never fire for a preview owned without a prior MIDI voice, and panic
 * must not depend on one.
 *
 * Each mutation pushes bounded events into a small ring; the caller pops and
 * applies them right after the drained message:
 *   VM_EV_START   set pitch to (channel, note), then chimera_start
 *   VM_EV_LEGATO  set pitch to (channel, note), then chimera_transition
 *   VM_EV_PITCH   set pitch to (channel, note) only
 *   VM_EV_STOP    chimera_stop — but ONLY while the key stack owns the voice
 *                 (the caller then marks the owner silent); while the UI
 *                 mouse preview owns it the event is suppressed (the preview
 *                 keeps sounding; see the vm_owner_* machine)
 * Pitch events carry the sounding key's CHANNEL, whose bend the caller
 * applies; a bend on any other channel is stored but emits nothing.
 */

#define VM_NOTES_CHANNELS 16
#define VM_NOTES_NOTES 128
#define VM_NOTES_SLOTS (VM_NOTES_CHANNELS * VM_NOTES_NOTES) /* 2048 fixed keys */
#define VM_EVENTS_CAP 32 /* event ring capacity (power of two) */

#define VM_EV_NONE   0
#define VM_EV_START  1
#define VM_EV_LEGATO 2
#define VM_EV_PITCH  3
#define VM_EV_STOP   4

typedef struct {
    int32_t kind;
    uint8_t note;
    uint8_t channel; /* the key's channel; its bend applies to pitch events */
} vm_ev;

typedef struct {
    uint8_t active[VM_NOTES_SLOTS];   /* slot = channel * 128 + note */
    uint8_t released[VM_NOTES_SLOTS]; /* 1 = note-off received while pedaled */
    uint32_t stamp[VM_NOTES_SLOTS];   /* press order; the max active stamp sounds */
    uint8_t pedal[VM_NOTES_CHANNELS]; /* CC64 per channel */
    uint16_t bend[VM_NOTES_CHANNELS]; /* 14-bit per channel, 8192 centered */
    uint32_t counter;                 /* monotonic press-order source */
    uint8_t sounding;                 /* a MIDI-driven voice is (assumed) sounding */
    vm_ev events[VM_EVENTS_CAP];
    uint8_t ev_head;
    uint8_t ev_count;
} vm_notes;

void vm_notes_init(vm_notes *nt);
/* Clear every key, pedal, bend and pending event (toggling the destination
 * OFF must not leave a held MIDI voice armed for a re-enable). */
void vm_notes_reset(vm_notes *nt);
void vm_notes_note_on(vm_notes *nt, uint8_t channel, uint8_t note, uint8_t velocity); /* vel 0 = off */
void vm_notes_note_off(vm_notes *nt, uint8_t channel, uint8_t note);
void vm_notes_sustain(vm_notes *nt, uint8_t channel, uint8_t value);          /* CC64 */
void vm_notes_all_notes_off(vm_notes *nt, uint8_t channel);                   /* CC123 */
void vm_notes_pitch_bend(vm_notes *nt, uint8_t channel, uint8_t lsb, uint8_t msb); /* 0xEn */
vm_ev vm_notes_pop_event(vm_notes *nt);
float vm_notes_bend_semitones(const vm_notes *nt, uint8_t channel); /* -2..+2, 8192 = 0 */
/* The globally sounding key: 1 and channel/note filled through the out
 * pointers, or 0 when silent. */
int vm_notes_top(const vm_notes *nt, uint8_t *channel, uint8_t *note);

/* ------------------------------------------------ preview/voice ownership ---
 *
 * The AU's proven preview arbitration, mirrored as a tiny pure state machine:
 * exactly one owner controls the engine's single voice.
 *   VM_OWNER_NONE     nothing sounds; the next MIDI key or preview starts it
 *   VM_OWNER_MIDI     the MIDI key stack owns the voice
 *   VM_OWNER_PREVIEW  the UI mouse preview owns the voice; the key stack is
 *                     preserved untouched and resumes on release
 * While the preview owns the voice, MIDI note-offs/sustain/bend still update
 * the key state but their PITCH/STOP events must NOT reach the engine (the
 * caller checks vm_owner_get); a MIDI note-on CANCELS the preview and takes
 * over; an applied MIDI STOP returns the owner to NONE; CC120 panic cancels
 * it and silences everything. The caller owns all
 * engine calls; this machine only decides who acts and what a preview stop
 * means.
 * Directives returned by vm_owner_preview_stop:
 *   VM_OWNER_NOOP   the preview no longer owns (a stale mouse release after
 *                   a MIDI take-over or a panic): do nothing, state untouched
 *   VM_OWNER_RESUME keys remain: resume the top key (chimera_start at its
 *                   bent pitch with the current selection)
 *   VM_OWNER_STOP   no keys remain: stop the engine
 */
#define VM_OWNER_NONE    0
#define VM_OWNER_MIDI    1
#define VM_OWNER_PREVIEW 2

#define VM_OWNER_NOOP   0
#define VM_OWNER_RESUME 1
#define VM_OWNER_STOP   2

typedef struct {
    uint8_t owner;
} vm_owner;

void vm_owner_init(vm_owner *o);
int vm_owner_get(const vm_owner *o);
/* The UI mouse preview takes the engine (from any state). */
void vm_owner_preview_start(vm_owner *o);
/* A MIDI key takes over: cancels a preview. */
void vm_owner_midi_take(vm_owner *o);
/* The MIDI key stack emptied and the caller applied the STOP (chimera_stop):
 * the voice is silent — ownership returns to NONE so a later manual pitch
 * edit applies directly again instead of being stashed for a preview. */
void vm_owner_midi_stop(vm_owner *o);
/* CC120 panic: everything silenced, preview cancelled. */
void vm_owner_panic(vm_owner *o);
/* The engine's voice died (non-finite reset / shutdown). */
void vm_owner_reset(vm_owner *o);
/* The UI mouse release: only a preview that still owns acts. */
int vm_owner_preview_stop(vm_owner *o, int has_keys);

/* --------------------------------------------------------- message queue ---
 *
 * Bounded, preallocated SPSC ring of complete 3-byte messages. Producer =
 * the CoreMIDI read proc (one destination, one serialized callback);
 * consumer = the GUI main thread. Full queue drops the NEWEST message and
 * counts it (a dropped mid-transfer message self-heals at the next CC99;
 * a dropped note-off surfaces as a hanging note until the next panic — the
 * 255-slot capacity is far beyond what a 60 fps drain leaves queued).
 */

#define VM_QUEUE_CAP 256 /* power of two; the ring holds CAP - 1 messages */

typedef struct {
    uint8_t data[(VM_QUEUE_CAP)*3];
    uint32_t head; /* consumer index */
    uint32_t tail; /* producer index */
    uint32_t dropped;
} vm_queue;

void vm_queue_init(vm_queue *q);
/* Consumer-only, and only while no producer can run (post-disposal). */
void vm_queue_reset(vm_queue *q);
/* 0 = enqueued, -1 = full (dropped, counted). */
int vm_queue_push(vm_queue *q, uint8_t status, uint8_t d1, uint8_t d2);
/* 1 = one message out, 0 = empty. */
int vm_queue_pop(vm_queue *q, uint8_t *status, uint8_t *d1, uint8_t *d2);
uint32_t vm_queue_dropped(const vm_queue *q);

/* The shim's single shared queue (one destination per process). */
vm_queue *vm_queue_shared(void);

/* ------------------------------------------- parameter CC output mapping ---
 *
 * The standalone's UI-originated parameter changes leave the app as
 * dedicated channel-1 CCs so a DAW can record parameter automation. The
 * mapping is FIXED (standard-compliant: unassigned, non-reserved
 * controllers that never collide with the protocol CCs 6/38/98/99/100/101,
 * sustain 64 or panic 120/123): engine indices 0..11 map to CC20..31 and
 * 12..28 to CC102..118 (chimera.h's CHIMERA_PARAM_COUNT is 29). NRPN stays
 * PRONUNCIATION-ONLY (CC6 dictionary + CC38 value): parameters never ride
 * NRPN, no parameter dictionary exists, and there is no master gain
 * mapping (the standalone has none).
 *
 * A mapped CC byte spans the engine's parameter range linearly:
 *   encode: round((value - min) / (max - min) * 127), clamped to 0..127
 *     (below-range and non-finite values give 0, above-range gives 127,
 *     a degenerate range only ever means min)
 *   decode: min + (value / 127) * (max - min)
 * The mapping is identical in both directions (vm_param_from_cc inverts
 * vm_param_cc); an incoming mapped CC therefore decodes to the same value
 * a UI change with it would encode from.
 */

int vm_param_cc(int param);   /* engine index -> CC number, -1 when unmapped */
int vm_param_from_cc(int cc); /* CC number -> engine index, -1 when unmapped */
uint8_t vm_param_encode(float min, float max, float value);
float vm_param_decode(float min, float max, uint8_t value);
/* One mapped channel-1 CC message (0xB0, cc, value) staged into `out`;
 * unmapped engine indices stage nothing. */
void vm_param_emit(vm_queue *out, int param, uint8_t value);

/* ------------------------------------------------- preview note output ---
 *
 * The preview/speak hold leaves the standalone as a real channel-1 note so
 * a DAW can record it with the exact microtonal pitch: EVERY accepted
 * preview start runs the transaction vm_pout_preview_stage_phoneme +
 * vm_pout_preview_stage_pitch + vm_pout_preview_stage_note, flushing
 * between the phases and requesting a ~2 ms recording gap (vm_recording_gap)
 * at the one boundary that needs it: the CURRENT phoneme's canonical IPA
 * dictionary-127 NRPN snapshot goes out first (self-contained recordings
 * even when the phoneme was selected before record-arm), then the 14-bit
 * bend (LSB then MSB) — receivers are assumed to keep their own standard
 * ±2-semitone RPN Pitch Bend Sensitivity, so NO RPN setup is sent — then —
 * through the recording gap so the DAW cannot record the note-on BEFORE
 * its bend at the same tick (real Logic captures reordered same-tick
 * ON/BEND) — the note-on velocity 127. A normal start therefore requests
 * ONE gap, after the flushed snapshot + bend and before the note-on. The
 * snapshot transaction itself (vm_pron_select) is the protocol's plain
 * six-message exchange (no placeholder). The note math quantizes the
 * accepted pitch:
 *   note = clamp(round(69 + 12*log2(hz/440)), 0..127)
 *   bend = round(8192 + (exact_midi - note) * 4096), 0..16383
 * where exact_midi is the unrounded 12-TET position. The bend range IS the
 * ±2-semitone representation: a raw rounded bend outside 0..16383 would
 * need a clamping that changes the pitch, so the pitch is NOT representable
 * and nothing is emitted (never a wrong note) — bend 16384, the exact
 * +2-semitone boundary above note 127, is refused exactly like any value
 * beyond it (the 14-bit range ends at 16383; Swift PreviewNoteMIDI parity).
 * The caller keeps the local preview sounding and reports the boundary.
 *
 * Exactly-once endings are the machine's own invariant: every ending
 * (normal release, MIDI take-over, panic, engine reset, disable, a
 * repeated preview start) emits note-off + bend center AT MOST once, only
 * while a note is outstanding; a stale stop with nothing outstanding
 * emits nothing. A live pitch edit on the sounding preview re-bends the
 * same note, ends + restarts when the nearest note changes (bend BEFORE
 * the new note-on, so a recorded playback never sounds a wrong pitch),
 * ends cleanly when the pitch leaves the representable range, and begins
 * a fresh sequence when it re-enters. All messages are channel 1:
 * 0xB0 CC, 0xE0 bend, 0x90 note-on (velocity 127), 0x80 note-off
 * (velocity 0).
 */

typedef struct {
    uint8_t active; /* an output note-on is outstanding (not yet ended) */
    uint8_t note;   /* the outstanding note number */
    uint16_t bend;  /* the outstanding 14-bit bend */
} vm_pout;

void vm_pout_init(vm_pout *po);
/* Nothing can be outstanding any more (post-disable/reset): a later stop
 * emits nothing instead of a stale note-off. */
void vm_pout_reset(vm_pout *po);
int vm_pout_active(const vm_pout *po);
/* The exact (unrounded) 12-TET position of hz: 69 + 12*log2(hz/440). */
float vm_pout_exact_midi(float hz);
/* Quantize hz: 1 and note/bend filled when representable (note 0..127 with
 * the rounded bend inside 0..16383 — the ±2-semitone band, its exact +2
 * edge refused), 0 when not (out untouched). */
int vm_pout_quantize(float hz, uint8_t *note, uint16_t *bend);

/* An accepted preview start at the accepted pitch: ends any still-
 * outstanding note first (repeated start), then stages bend + note-on when
 * hz is representable; an unrepresentable hz stages nothing. The ATOMIC
 * one-call form of the standalone transaction's bend + note-on phases
 * (also the live-pitch re-entry path); the previewStart binding instead
 * runs the split form below so it can flush and gap between the bend and
 * the note-on. Returns 1 when a note is sounding on output after the call. */
int vm_pout_preview_start(vm_pout *po, vm_queue *out, float hz);

/* PHASE 1 (of the standalone's accepted-preview-start OUTPUT transaction):
 * ends any still-outstanding note exactly once (a repeated start), then
 * stages the CURRENT phoneme's canonical IPA dictionary-127 NRPN selection
 * (vm_pron_select — the same six-message exchange an explicit UI selection
 * emits). The caller flushes this batch together with the pitch phase's
 * bend (vm_pout_preview_stage_pitch) and requests the recording gap
 * (vm_recording_gap) BEFORE staging the note-on
 * (vm_pout_preview_stage_note), so a DAW recording this source keeps the
 * bend ahead of the note-on. Each recording is thereby SELF-CONTAINED even
 * when the phoneme was selected before the DAW started recording: a replay
 * from any receiver state applies this phoneme first, then the later
 * recorded selections (an initial A picked pre-arm is captured by the first
 * preview start instead of being lost to whatever the receiver holds at
 * replay time). The caller resolves `phoneme_index` from the SYMBOL THE
 * PREVIEW STARTED WITH (chimera_phoneme_index on it — what actually
 * sounds, not a separate mirror); the planner stays engine-independent.
 * Returns 1 when a snapshot transaction was staged, 0 when nothing was
 * staged (NULL arguments or an index outside the actual 1..99 payload
 * range: no NRPN at all — the cleanup alone then, when one was
 * outstanding). Pure output: the caller's selection mirror and
 * articulation are its own business (no selected-state change, no
 * re-articulation — the engine start happened before this was called). */
int vm_pout_preview_stage_phoneme(vm_pout *po, vm_queue *out,
                                  int phoneme_index);

/* PHASE 2: quantize the accepted pitch and stage the 14-bit bend — WITHOUT
 * the note-on (and with NO RPN setup: receivers keep their own standard
 * ±2-semitone Pitch Bend Sensitivity), so the caller can flush (with the
 * snapshot batch), request the recording gap (vm_recording_gap), and only
 * then stage the note-on (vm_pout_preview_stage_note): a DAW that reorders
 * same-tick note-on/pitch-bend (real Logic captures wrote ON before BEND)
 * keeps the bend ahead of the note it shapes. Fills *note_out with the
 * quantized note for phase 3 and records the planned note/bend in po — the
 * output note becomes outstanding (po->active) only at the phase-3 note-on.
 * Returns 1 when the bend staged (a gap must follow the flush), 0 when hz
 * is unrepresentable: nothing at all is staged, no gap follows, and no
 * note-on may be staged (the boundary report is the caller's). */
int vm_pout_preview_stage_pitch(vm_pout *po, vm_queue *out, float hz,
                                uint8_t *note_out);

/* PHASE 3 (the last): stage the note-on (velocity 127) for the note phase
 * 2 filled, marking the output note outstanding (po->active — echo
 * suppression and the exactly-once endings arm here). The caller flushes
 * this batch as the last output of the start. */
void vm_pout_preview_stage_note(vm_pout *po, vm_queue *out, uint8_t note);
/* A live pitch edit on the sounding preview (see above). Returns 1 when a
 * note is sounding on output after the call. */
int vm_pout_preview_pitch(vm_pout *po, vm_queue *out, float hz);
/* The preview ended (release, take-over, panic, reset, disable): ends the
 * outstanding note once (note-off then bend center); a stale stop with
 * nothing outstanding stages nothing. Returns 1 when it ended a note. */
int vm_pout_preview_stop(vm_pout *po, vm_queue *out);

/* Echo suppression for an external MIDI loop: while an emitted preview note
 * is outstanding (po->active), the app's own channel-1 note-on/note-off at
 * po->note can come BACK as destination input — a DAW track whose input is
 * this source and whose MIDI-thru output is this destination round-trips
 * every emitted message. Reaching the note machine, the echoed note-on
 * would fire VM_EV_START (a take-over that cancels the preview), and the
 * exactly-once cleanup note-off that take-over emits (vm_pout_preview_stop)
 * would return in turn and stop the voice mid-hold: a Speak hold — and
 * every key sounded under it — dies within one round trip. Returns 1 when
 * the message is the app's own echoed output and must be suppressed before
 * vm_notes_*, 0 when it must apply.
 *
 * Scope is deliberately minimal: ONLY (channel 1, the outstanding po->note)
 * note on/off is gated while it is outstanding — note-on velocity 0 rides
 * the same 0x90 kind (velocity is not part of the decision; the caller
 * normalizes it), every other channel, every other note, and ALL CC/bend
 * traffic passes unchanged, and the output planners themselves are
 * untouched. The gate is pure and SELF-DISARMING: it reads only po->active,
 * which every ending (preview stop, take-over, panic, reset, disable)
 * clears exactly once, so once the preview's note has ended the same note
 * passes again — recorded playback into the standalone (nothing
 * outstanding) is never gated.
 *
 * Accepted trade-off: while a preview is output-active, a GENUINE channel-1
 * note-on/off at exactly the emitted pitch is indistinguishable from the
 * echo and is suppressed too — during a live preview hold the voice stays
 * preview-owned at that pitch instead of a destructive retrigger/kill, and
 * the note applies again the moment the emitted note ends. One note on one
 * channel for the lifetime of one emitted note cannot strand recorded
 * playback or any other input. */
int vm_pout_echo_suppress(const vm_pout *po, uint8_t status, uint8_t d1);

/* ------------------------------------- pronunciation selection output ---
 *
 * An explicit UI phoneme selection (the standalone's select_phoneme host
 * wrapper, AFTER the symbol resolved to a canonical catalog index) leaves
 * the app as the canonical IPA dictionary-127 NRPN transaction — the SAME
 * plain six-message exchange incoming pronunciation uses — so a DAW records
 * the pick and a recorded preview note plays back with the selected phoneme.
 * Exact protocol order, all channel 1 (0xB0):
 *   1. CC99  = 0        NRPN MSB — parameter 0
 *   2. CC98  = 0        NRPN LSB — the pronunciation selection 0/0
 *   3. CC6   = 127      the IPA dictionary (chimera.h's
 *                       CHIMERA_NRPN_DICTIONARY_IPA)
 *   4. CC38 = index+1   the SHIFTED IPA payload — the canonical catalog
 *                       index + 1 (1..99; the unused value 0 never names a
 *                       phoneme) — the selection applies here
 *   5. CC101 = 127      RPN Null MSB
 *   6. CC100 = 127      RPN Null LSB
 * The trailing Null pair deselects afterwards (a courtesy to the stream,
 * not a terminator the decoder requires — the data applied at CC38).
 *
 * EVERY resolved selection stages the six-message exchange exactly once,
 * including a re-selection of the SAME index (the AU's uiSelectPhoneme
 * parity: the no-rearticulation rule is the caller's engine handling, not
 * an output rule — a recorded stream must re-select the phoneme to
 * reproduce it). Incoming pronunciation transfers never reach this
 * function (the sender already holds the phoneme; echoing would
 * double-record). This planner stays engine-independent: the caller
 * resolves the index through the engine catalog first
 * (0..chimera_phoneme_count()-1, the 99-row catalog), and the only guard
 * here is the protocol's ACTUAL payload range — the shifted payload must
 * stay inside 1..99, because a receiver maps exactly those values
 * (value-1) and nothing above; an index whose payload would exceed 99
 * stages nothing (never a partial or dead transaction).
 *
 * Returns 1 when the six-message exchange was staged (a valid index), 0
 * when nothing was staged (a NULL queue or an out-of-range index) — the
 * caller's single source for "did a snapshot go out" decisions. */
int vm_pron_select(vm_queue *out, int index);

/* --------------------------------------------------- MIDI 1 byte assembler ---
 *
 * Legacy CoreMIDI packets are raw byte streams and MAY split a message,
 * running status or a sysex across packets/read callbacks. The parser keeps
 * that stream state across vm_parser_bytes calls (and therefore across
 * packets and read-proc invocations); the shim resets it on enable/disable.
 * Realtime bytes (0xF8..0xFF) interleave anywhere without disturbing state.
 * Complete messages the standalone consumes (note off/on, control change,
 * pitch bend) are enqueued into `q`; everything else is assembled only to
 * keep the stream sane.
 */

typedef struct {
    uint8_t running;    /* live running-status byte; 0 = none */
    uint8_t in_sysex;   /* skipping sysex data until 0xF7 */
    uint8_t msg_status; /* status of the message being assembled; 0 = none */
    uint8_t msg_need;   /* data bytes msg_status requires */
    uint8_t msg_len;    /* data bytes collected so far */
    uint8_t msg[2];     /* collected data bytes */
} vm_parser;

void vm_parser_init(vm_parser *p);
void vm_parser_bytes(vm_parser *p, vm_queue *q, const uint8_t *bytes, unsigned len);

/* -------------------------------------------------------- CoreMIDI shim ---
 *
 * macOS-only real implementation (gui/src/virtual_midi_coremidi.c); non-mac
 * builds stub everything and vm_enable always fails. All calls are
 * main-thread only. Client and endpoint names embed the PID so multiple app
 * instances coexist (destination: "mini-chimera standalone <pid>", source:
 * "mini-chimera standalone <pid> Output").
 *
 * Disabling tears down CoreMIDI and resets the queue/parser. The CALLER
 * (gui/src/virtual_midi.zig's toggle) additionally clears the voice state,
 * stops a MIDI-owned sounding voice and stages the active-preview output
 * cleanup BEFORE calling this, so the note-off lands while the source
 * still exists: no message can arrive while disabled, so a held note
 * would otherwise ring forever.
 */

/* Create the client + virtual destination + virtual source and start
 * queueing. Idempotent while enabled; 1 on success, 0 on failure (nothing
 * created then). */
int vm_enable(void);
/* Dispose the destination and source, then the client, then reset the
 * queue and parser. Idempotent. */
void vm_disable(void);
/* The unique endpoint name (static storage, valid while enabled), else NULL. */
const char *vm_endpoint_name(void);
/* Pop one message from the shared queue: 1 = message, 0 = empty. */
int vm_pop(uint8_t *status, uint8_t *d1, uint8_t *d2);
/* Messages dropped at the shared queue's full condition since enable. */
uint32_t vm_dropped(void);
/* Send one complete 3-byte channel message through the virtual source
 * (MIDIReceived, one packet per call). Main thread only; 1 when the source
 * exists and the packet was delivered. */
int vm_send(uint8_t status, uint8_t d1, uint8_t d2);

/* The recommended recording gap: ~2 ms of timestamp separation, empirically
 * enough for a DAW's recording engine to keep same-tick events distinct
 * instead of coalescing or reordering them — a normal preview start
 * requests ONE of these gaps, after the flushed phoneme snapshot + pitch
 * bend and before the note-on (keeping the bend ahead of the note-on,
 * which real Logic captures wrote first at the same tick). */
#define VM_RECORDING_GAP_US 2000u

/* Request a recording gap: every packet sent from the virtual source
 * BEFORE `microseconds` of real time have passed is timestamped at that
 * future host time, so a DAW recording this source sees the messages sent
 * now (a preview start's just-flushed snapshot + bend) separated from the
 * messages sent next (the note-on) by the requested interval — while the
 * SEND ORDER itself is untouched and nothing blocks: the floor is a packet
 * timestamp, not a sleep, so local audio never waits. The floor self-
 * expires once real time passes it (later sends are timestamped immediate
 * again); a fresh request overwrites any pending floor. No-op while
 * disabled. Main thread only. */
void vm_recording_gap(uint32_t microseconds);

#ifdef __cplusplus
}
#endif

#endif /* VIRTUAL_MIDI_H */
