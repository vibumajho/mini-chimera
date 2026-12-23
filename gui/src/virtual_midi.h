/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Standalone virtual-MIDI destination: the pure protocol/voicing/parser logic
 * and the macOS CoreMIDI shim API for gui/src/main.zig. NOT the plugin path —
 * the Audio Unit keeps its host-driven MIDI; nothing here is linked into
 * plugin-ui.
 *
 * Four platform-free layers share this header (gui/src/virtual_midi.c):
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
 * The shim (gui/src/virtual_midi_coremidi.c) adds the client/destination
 * lifecycle and resets the parser/queue on enable/disable; on non-macOS
 * builds it compiles to stubs that never enable, so "off" means no MIDI
 * client/destination exists anywhere.
 *
 * Thread model (binding): the CoreMIDI read proc runs on CoreMIDI's own
 * thread and ONLY feeds packet bytes into the parser and its preallocated
 * queue — it never calls the engine, allocates, or touches the UI/audio. The
 * GUI main thread owns the engine and drains the queue once per frame. The
 * parser/queue state is per-process static shim state (one destination per
 * process), so multiple app instances stay independent.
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
 * dictionaries are chimera.h's CHIMERA_NRPN_DICTIONARY_IPA = 73 — the value
 * is the canonical catalog index 0..98 — and CHIMERA_NRPN_DICTIONARY_ARPABET
 * = 76 — the value is the original one-letter byte of the first 39 entries):
 * this decoder reports every completed transfer, so unknown pairs do nothing
 * at the resolver while the selection and current dictionary stay in place.
 */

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
 * instances coexist (endpoint: "mini-chimera standalone <pid>").
 *
 * Disabling tears down CoreMIDI and resets the queue/parser. The CALLER
 * (gui/src/virtual_midi.zig's toggle) additionally clears the voice state
 * and stops a MIDI-owned sounding voice: no message can arrive while
 * disabled, so a held note would otherwise ring forever.
 */

/* Create the client + virtual destination and start queueing. Idempotent
 * while enabled; 1 on success, 0 on failure (nothing created then). */
int vm_enable(void);
/* Dispose the destination and client, then reset the queue and parser.
 * Idempotent. */
void vm_disable(void);
/* The unique endpoint name (static storage, valid while enabled), else NULL. */
const char *vm_endpoint_name(void);
/* Pop one message from the shared queue: 1 = message, 0 = empty. */
int vm_pop(uint8_t *status, uint8_t *d1, uint8_t *d2);
/* Messages dropped at the shared queue's full condition since enable. */
uint32_t vm_dropped(void);

#ifdef __cplusplus
}
#endif

#endif /* VIRTUAL_MIDI_H */
