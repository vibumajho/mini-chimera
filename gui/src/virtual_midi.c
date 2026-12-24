/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Virtual-MIDI protocol/parser/voicing/queue/output-planner logic (see
 * virtual_midi.h for the contracts). Platform-free: no CoreMIDI includes, no
 * allocation, no IO —
 * everything operates on caller-provided fixed storage, so the focused
 * scenario tests (gui/tests/test_virtual_midi.c) exercise exactly the code
 * the standalone GUI runs.
 */

#include "virtual_midi.h"

#include <math.h>
#include <string.h>

_Static_assert((VM_QUEUE_CAP & (VM_QUEUE_CAP - 1)) == 0, "VM_QUEUE_CAP must be a power of two");
_Static_assert((VM_EVENTS_CAP & (VM_EVENTS_CAP - 1)) == 0, "VM_EVENTS_CAP must be a power of two");

/* ------------------------------------------------------- pronunciation NRPN --- */

void vm_nrpn_init(vm_nrpn *nr)
{
    if (nr == NULL)
        return;
    memset(nr, 0, sizeof *nr);
}

/* Some other selection took over the channel (or ours completed a Null):
 * nothing of ours survives, the armed dictionary included. */
static void ch_deselect(vm_nrpn_ch *ch)
{
    ch->nrpn_msb_zero = 0;
    ch->active = 0;
    ch->dict_armed = 0;
    ch->dictionary = 0;
    ch->null_msb = 0;
    ch->null_lsb = 0;
}

int vm_nrpn_feed(vm_nrpn *nr, uint8_t status, uint8_t controller, uint8_t value,
                 vm_pronunciation *out)
{
    if (nr == NULL || out == NULL)
        return 0;
    if ((status & 0xF0u) != 0xB0u)
        return 0; /* notes and friends: ignored */
    vm_nrpn_ch *ch = &nr->ch[status & 0x0Fu];
    switch (controller) {
    case 99: /* CC99 opens a new NRPN selection: resets the armed dictionary
              * and stale Null halves, whatever the value */
        ch->nrpn_msb_zero = (uint8_t)(value == 0);
        ch->active = 0;
        ch->dict_armed = 0;
        ch->dictionary = 0;
        ch->null_msb = 0;
        ch->null_lsb = 0;
        break;
    case 98: /* CC98 completes the selection; only 0/0 is ours */
        ch->active = (uint8_t)(ch->nrpn_msb_zero && value == 0);
        ch->dict_armed = 0;
        ch->dictionary = 0;
        ch->null_msb = 0;
        ch->null_lsb = 0;
        break;
    case 6: /* CC6: (re-)arms the dictionary under our selection; a newer CC6
             * replaces it even when the value is unknown */
        if (ch->active) {
            ch->dict_armed = 1;
            ch->dictionary = value;
        }
        break;
    case 38: /* CC38: report the completed transfer — the armed dictionary
              * PERSISTS across CC38 values (the AU contract: successive
              * phonemes without a fresh CC6) until a new CC6, a fresh NRPN
              * selection, a foreign selection or a completed RPN Null
              * re-arms/clears it. Whether the pair is known is the
              * resolver's job, not the decoder's. */
        if (!ch->active || !ch->dict_armed)
            break; /* no armed dictionary under this selection: nothing */
        out->dictionary = ch->dictionary;
        out->value = value;
        return 1;
    case 101: /* CC101: RPN MSB — the Null half deselects only when complete */
        if (value == 127) {
            ch->null_msb = 1;
            if (ch->null_lsb)
                ch_deselect(ch);
        } else {
            ch_deselect(ch);
        }
        break;
    case 100: /* CC100: RPN LSB — Null halves work in either order */
        if (value == 127) {
            ch->null_lsb = 1;
            if (ch->null_msb)
                ch_deselect(ch);
        } else {
            ch_deselect(ch);
        }
        break;
    default:
        break; /* unrelated CC: ignored, state untouched */
    }
    return 0;
}

/* ------------------------------------------------------ monophonic voice --- */

#define VM_SLOT_NONE ((uint32_t)VM_NOTES_SLOTS)

static uint32_t slot_index(uint8_t channel, uint8_t note)
{
    return (uint32_t)channel * VM_NOTES_NOTES + (uint32_t)note;
}

static uint8_t slot_channel(uint32_t slot)
{
    return (uint8_t)(slot / VM_NOTES_NOTES);
}

static uint8_t slot_note(uint32_t slot)
{
    return (uint8_t)(slot % VM_NOTES_NOTES);
}

/* The globally sounding key: the highest-press-order active slot. Unique
 * stamps make this deterministic; the scan is bounded by the 2048 fixed
 * slots. */
static uint32_t notes_top_slot(const vm_notes *nt)
{
    uint32_t best = VM_SLOT_NONE;
    uint32_t best_stamp = 0;
    for (uint32_t i = 0; i < VM_NOTES_SLOTS; i++) {
        if (nt->active[i] != 0 && nt->stamp[i] > best_stamp) {
            best_stamp = nt->stamp[i];
            best = i;
        }
    }
    return best;
}

static void ev_push(vm_notes *nt, int32_t kind, uint8_t channel, uint8_t note)
{
    if (nt->ev_count >= VM_EVENTS_CAP)
        return; /* bounded: the oldest events matter least; drop the newest */
    const uint8_t idx = (uint8_t)((nt->ev_head + nt->ev_count) & (VM_EVENTS_CAP - 1));
    nt->events[idx].kind = kind;
    nt->events[idx].channel = channel;
    nt->events[idx].note = note;
    nt->ev_count++;
}

/* After removals: an emptied sounding voice stops, a changed top is a
 * pitch-only reveal (no re-articulation). The STOP event reports the
 * removed top's channel; a PITCH reveal reports the new top's key. */
static void reveal_after_removal(vm_notes *nt, uint32_t prev_top)
{
    if (nt->sounding == 0)
        return;
    const uint32_t top = notes_top_slot(nt);
    if (top == VM_SLOT_NONE) {
        nt->sounding = 0;
        ev_push(nt, VM_EV_STOP, slot_channel(prev_top), 0);
    } else if (top != prev_top) {
        ev_push(nt, VM_EV_PITCH, slot_channel(top), slot_note(top));
    }
}

/* Clear every key of one channel (the per-channel panic/all-notes-off base). */
static void clear_channel(vm_notes *nt, uint8_t channel)
{
    const uint32_t base = slot_index(channel, 0);
    for (uint32_t i = base; i < base + VM_NOTES_NOTES; i++) {
        nt->active[i] = 0;
        nt->released[i] = 0;
    }
    nt->pedal[channel] = 0;
}

void vm_notes_reset(vm_notes *nt)
{
    if (nt == NULL)
        return;
    memset(nt, 0, sizeof *nt);
    for (uint8_t ch = 0; ch < VM_NOTES_CHANNELS; ch++)
        nt->bend[ch] = 8192;
}

void vm_notes_init(vm_notes *nt)
{
    vm_notes_reset(nt);
}

void vm_notes_note_on(vm_notes *nt, uint8_t channel, uint8_t note, uint8_t velocity)
{
    if (nt == NULL || channel >= VM_NOTES_CHANNELS || note >= VM_NOTES_NOTES)
        return;
    if (velocity == 0) {
        vm_notes_note_off(nt, channel, note);
        return;
    }
    const uint32_t prev_top = notes_top_slot(nt);
    const uint8_t was_sounding = nt->sounding;
    const uint32_t idx = slot_index(channel, note);
    const int repressed_top = (prev_top == idx); /* the sounding key itself */
    nt->active[idx] = 1;
    nt->released[idx] = 0;
    nt->counter++;
    nt->stamp[idx] = nt->counter;
    if (was_sounding == 0) {
        nt->sounding = 1;
        ev_push(nt, VM_EV_START, channel, note);
    } else if (repressed_top != 0) {
        ev_push(nt, VM_EV_START, channel, note); /* same-key re-press: re-articulate */
    } else {
        ev_push(nt, VM_EV_LEGATO, channel, note); /* overlap: co-articulate into it */
    }
}

void vm_notes_note_off(vm_notes *nt, uint8_t channel, uint8_t note)
{
    if (nt == NULL || channel >= VM_NOTES_CHANNELS || note >= VM_NOTES_NOTES)
        return;
    const uint32_t idx = slot_index(channel, note);
    if (nt->active[idx] == 0)
        return; /* not held: nothing */
    if (nt->pedal[channel] != 0) {
        nt->released[idx] = 1; /* deferred until this channel's pedal lifts */
        return;
    }
    const uint32_t prev_top = notes_top_slot(nt);
    nt->active[idx] = 0;
    nt->released[idx] = 0;
    reveal_after_removal(nt, prev_top);
}

/* drop only the released keys of one channel */
static void clear_channel_released(vm_notes *nt, uint8_t channel)
{
    const uint32_t base = slot_index(channel, 0);
    for (uint32_t i = base; i < base + VM_NOTES_NOTES; i++) {
        if (nt->active[i] != 0 && nt->released[i] != 0) {
            nt->active[i] = 0;
            nt->released[i] = 0;
        }
    }
}

void vm_notes_sustain(vm_notes *nt, uint8_t channel, uint8_t value)
{
    if (nt == NULL || channel >= VM_NOTES_CHANNELS)
        return;
    const int down = value >= 64;
    if (down == (int)nt->pedal[channel])
        return;
    nt->pedal[channel] = (uint8_t)(down != 0);
    if (down)
        return;
    /* This channel's pedal up: release its deferred keys; one global reveal. */
    const uint32_t prev_top = notes_top_slot(nt);
    clear_channel_released(nt, channel);
    reveal_after_removal(nt, prev_top);
}

void vm_notes_all_notes_off(vm_notes *nt, uint8_t channel)
{
    if (nt == NULL || channel >= VM_NOTES_CHANNELS)
        return;
    const uint32_t prev_top = notes_top_slot(nt);
    clear_channel(nt, channel);
    reveal_after_removal(nt, prev_top);
}

/* CC120 is NOT event-mediated (see the header): the caller clears the whole
 * key state with vm_notes_reset, cancels preview ownership and resets the
 * engine unconditionally, so no pure note event can gate it. */

void vm_notes_pitch_bend(vm_notes *nt, uint8_t channel, uint8_t lsb, uint8_t msb)
{
    if (nt == NULL || channel >= VM_NOTES_CHANNELS)
        return;
    nt->bend[channel] = (uint16_t)((((uint16_t)(msb & 0x7Fu)) << 7) | (uint16_t)(lsb & 0x7Fu));
    if (nt->sounding != 0) {
        /* only a bend on the sounding key's OWN channel moves the voice:
         * other channels' wheels are stored but emit nothing */
        const uint32_t top = notes_top_slot(nt);
        if (top != VM_SLOT_NONE && slot_channel(top) == channel)
            ev_push(nt, VM_EV_PITCH, channel, slot_note(top));
    }
}

vm_ev vm_notes_pop_event(vm_notes *nt)
{
    vm_ev ev = {VM_EV_NONE, 0, 0};
    if (nt == NULL || nt->ev_count == 0)
        return ev;
    ev = nt->events[nt->ev_head];
    nt->ev_head = (uint8_t)((nt->ev_head + 1) & (VM_EVENTS_CAP - 1));
    nt->ev_count--;
    return ev;
}

float vm_notes_bend_semitones(const vm_notes *nt, uint8_t channel)
{
    if (nt == NULL || channel >= VM_NOTES_CHANNELS)
        return 0.0f;
    return ((float)(int32_t)nt->bend[channel] - 8192.0f) / 8192.0f * 2.0f;
}

int vm_notes_top(const vm_notes *nt, uint8_t *channel, uint8_t *note)
{
    if (nt == NULL)
        return 0;
    const uint32_t top = notes_top_slot(nt);
    if (top == VM_SLOT_NONE)
        return 0;
    if (channel != NULL)
        *channel = slot_channel(top);
    if (note != NULL)
        *note = slot_note(top);
    return 1;
}

/* ------------------------------------------------ preview/voice ownership --- */

void vm_owner_init(vm_owner *o)
{
    if (o == NULL)
        return;
    o->owner = VM_OWNER_NONE;
}

int vm_owner_get(const vm_owner *o)
{
    return o == NULL ? VM_OWNER_NONE : o->owner;
}

void vm_owner_preview_start(vm_owner *o)
{
    if (o == NULL)
        return;
    o->owner = VM_OWNER_PREVIEW;
}

void vm_owner_midi_take(vm_owner *o)
{
    if (o == NULL)
        return;
    o->owner = VM_OWNER_MIDI; /* cancels a preview */
}

void vm_owner_midi_stop(vm_owner *o)
{
    if (o == NULL)
        return;
    o->owner = VM_OWNER_NONE; /* the stack emptied: the voice is silent */
}

void vm_owner_panic(vm_owner *o)
{
    if (o == NULL)
        return;
    o->owner = VM_OWNER_NONE; /* everything silenced, preview cancelled */
}

void vm_owner_reset(vm_owner *o)
{
    if (o == NULL)
        return;
    o->owner = VM_OWNER_NONE;
}

int vm_owner_preview_stop(vm_owner *o, int has_keys)
{
    if (o == NULL || o->owner != VM_OWNER_PREVIEW)
        return VM_OWNER_NOOP; /* stale release after a MIDI take-over or a
                               * panic: do nothing, ownership untouched */
    o->owner = has_keys ? VM_OWNER_MIDI : VM_OWNER_NONE;
    return has_keys ? VM_OWNER_RESUME : VM_OWNER_STOP;
}

/* --------------------------------------------------------- message queue --- */

void vm_queue_init(vm_queue *q)
{
    if (q == NULL)
        return;
    q->head = 0;
    q->tail = 0;
    q->dropped = 0;
    /* data is left uninitialized: every slot is written before it is read */
}

void vm_queue_reset(vm_queue *q)
{
    if (q == NULL)
        return;
    q->head = 0;
    q->tail = 0;
    q->dropped = 0;
}

int vm_queue_push(vm_queue *q, uint8_t status, uint8_t d1, uint8_t d2)
{
    if (q == NULL)
        return -1;
    const uint32_t head = __atomic_load_n(&q->head, __ATOMIC_ACQUIRE);
    const uint32_t tail = q->tail; /* producer-owned */
    const uint32_t next = (tail + 1u) & (uint32_t)(VM_QUEUE_CAP - 1);
    if (next == head) {
        __atomic_fetch_add(&q->dropped, 1u, __ATOMIC_RELAXED);
        return -1; /* full: drop the newest message */
    }
    uint8_t *slot = &q->data[tail * 3u];
    slot[0] = status;
    slot[1] = d1;
    slot[2] = d2;
    __atomic_store_n(&q->tail, next, __ATOMIC_RELEASE);
    return 0;
}

int vm_queue_pop(vm_queue *q, uint8_t *status, uint8_t *d1, uint8_t *d2)
{
    if (q == NULL || status == NULL || d1 == NULL || d2 == NULL)
        return 0;
    const uint32_t tail = __atomic_load_n(&q->tail, __ATOMIC_ACQUIRE);
    const uint32_t head = q->head; /* consumer-owned */
    if (head == tail)
        return 0;
    const uint8_t *slot = &q->data[head * 3u];
    *status = slot[0];
    *d1 = slot[1];
    *d2 = slot[2];
    __atomic_store_n(&q->head, (head + 1u) & (uint32_t)(VM_QUEUE_CAP - 1), __ATOMIC_RELEASE);
    return 1;
}

uint32_t vm_queue_dropped(const vm_queue *q)
{
    if (q == NULL)
        return 0;
    return __atomic_load_n(&q->dropped, __ATOMIC_RELAXED);
}

static vm_queue g_shared_queue;

vm_queue *vm_queue_shared(void)
{
    return &g_shared_queue;
}

/* ------------------------------------------- parameter CC output mapping --- */

/* The fixed principal-approved mapping (see the header): engine 0..11 ->
 * CC20..31 and 12..28 -> CC102..118, i.e. +20 on the low band and +90 on
 * the high band. CHIMERA_PARAM_COUNT is 29 (chimera.h); this file stays
 * engine-independent, so the bounds are pinned here. */
int vm_param_cc(int param)
{
    if (param >= 0 && param <= 11)
        return param + 20;
    if (param >= 12 && param <= 28)
        return param + 90;
    return -1;
}

int vm_param_from_cc(int cc)
{
    if (cc >= 20 && cc <= 31)
        return cc - 20;
    if (cc >= 102 && cc <= 118)
        return cc - 90;
    return -1;
}

uint8_t vm_param_encode(float min, float max, float value)
{
    const float span = max - min;
    if (!(span > 0.0f))
        return 0; /* degenerate range: only min exists */
    float norm = (value - min) / span;
    if (!(norm > 0.0f))
        return 0; /* below range or NaN: clamp to min's byte */
    if (norm > 1.0f)
        norm = 1.0f; /* above range: clamp to max's byte */
    return (uint8_t)(norm * 127.0f + 0.5f); /* round half up, 0..127 */
}

float vm_param_decode(float min, float max, uint8_t value)
{
    if (!(max > min))
        return min;
    return min + ((float)value / 127.0f) * (max - min);
}

void vm_param_emit(vm_queue *out, int param, uint8_t value)
{
    if (out == NULL)
        return;
    const int cc = vm_param_cc(param);
    if (cc < 0)
        return; /* unmapped engine index: nothing to record */
    (void)vm_queue_push(out, 0xB0u, (uint8_t)cc, value);
}

/* ------------------------------------------------- preview note output --- */

/* round half away from zero without libm; every magnitude here is small
 * (bend spans, 12-TET positions), so plain float arithmetic is exact */
static int vm_round_nearest(float x)
{
    return (int)(x >= 0.0f ? x + 0.5f : x - 0.5f);
}

float vm_pout_exact_midi(float hz)
{
    return 69.0f + 12.0f * log2f(hz / 440.0f);
}

int vm_pout_quantize(float hz, uint8_t *note_out, uint16_t *bend_out)
{
    if (note_out == NULL || bend_out == NULL)
        return 0;
    if (!(hz > 0.0f))
        return 0; /* non-finite, zero or negative: unrepresentable */
    const float exact = vm_pout_exact_midi(hz);
    if (!(exact > -100000.0f && exact < 100000.0f))
        return 0; /* also rejects NaN/inf positions */
    int note = vm_round_nearest(exact);
    if (note < 0)
        note = 0;
    if (note > 127)
        note = 127;
    /* the exact position's offset from the chosen note, in ±2-semitone bend
     * units (4096 per semitone): the bend range IS the representation — a
     * raw rounded value outside 0..16383 (16384 is the exact +2 boundary)
     * would need a clamping that changes the pitch, so the pitch is
     * unrepresentable and is refused outright (Swift PreviewNoteMIDI
     * parity: guard bend >= 0, bend <= 16383) */
    const float bf = 8192.0f + (exact - (float)note) * 4096.0f;
    const int bend = vm_round_nearest(bf);
    if (bend < 0 || bend > 16383)
        return 0; /* bend 16384 = the exact +2 boundary: no standards-
                   * correct note-plus-bend representation exists */
    *note_out = (uint8_t)note;
    *bend_out = (uint16_t)bend;
    return 1;
}

#define VM_POUT_BEND_CENTER 8192

static void pout_cc(vm_queue *out, int cc, uint8_t value)
{
    (void)vm_queue_push(out, 0xB0u, (uint8_t)cc, value);
}

/* one 14-bit bend packet: LSB then MSB */
static void pout_bend(vm_queue *out, uint16_t bend)
{
    (void)vm_queue_push(out, 0xE0u, (uint8_t)(bend & 0x7Fu),
                        (uint8_t)((bend >> 7) & 0x7Fu));
}

static void pout_note_on(vm_queue *out, uint8_t note)
{
    (void)vm_queue_push(out, 0x90u, note, 127);
}

static void pout_note_off(vm_queue *out, uint8_t note)
{
    (void)vm_queue_push(out, 0x80u, note, 0);
}

/* begin (or re-begin) output at hz atomically: the bend and the note-on
 * stage as one batch — nothing when hz is not representable (the split
 * previewStart instead stages them separately, with the flush and recording
 * gap between the bend and the note-on) */
static int pout_begin(vm_pout *po, vm_queue *out, float hz)
{
    uint8_t note = 0;
    if (!vm_pout_preview_stage_pitch(po, out, hz, &note))
        return 0;
    vm_pout_preview_stage_note(po, out, note);
    return 1;
}

/* the exactly-once ending: note-off then bend center, only while a note is
 * outstanding */
static int pout_cleanup(vm_pout *po, vm_queue *out)
{
    if (!po->active)
        return 0;
    pout_note_off(out, po->note);
    pout_bend(out, VM_POUT_BEND_CENTER);
    po->active = 0;
    return 1;
}

void vm_pout_init(vm_pout *po)
{
    if (po == NULL)
        return;
    memset(po, 0, sizeof *po);
}

void vm_pout_reset(vm_pout *po)
{
    vm_pout_init(po);
}

int vm_pout_active(const vm_pout *po)
{
    return po == NULL ? 0 : po->active;
}

int vm_pout_preview_start(vm_pout *po, vm_queue *out, float hz)
{
    if (po == NULL || out == NULL)
        return 0;
    (void)pout_cleanup(po, out); /* a repeated start ends the old note once */
    return pout_begin(po, out, hz);
}

/* PHASE 1 of the standalone's accepted-preview-start OUTPUT transaction
 * (see the header): the old note ends exactly once, then the
 * CURRENT phoneme's canonical IPA dictionary-127 NRPN snapshot stages — the
 * protocol's plain six-message transaction (no placeholder). The caller
 * flushes this batch together with PHASE 2's bend and requests a
 * recording gap (vm_recording_gap) before staging PHASE 3's note-on, so a
 * DAW cannot record the note-on before its bend. Pure output: the caller's
 * selection mirror and articulation are its own business. */
int vm_pout_preview_stage_phoneme(vm_pout *po, vm_queue *out,
                                  int phoneme_index)
{
    if (po == NULL || out == NULL)
        return 0;
    (void)vm_pout_preview_stop(po, out); /* a repeated start: the old note
                                          * off exactly once, before
                                          * anything new is selected */
    return vm_pron_select(out, phoneme_index); /* 1 = a snapshot went out */
}

/* PHASE 2: the 14-bit bend WITHOUT the note-on — receivers keep
 * their own standard ±2-semitone RPN Pitch Bend Sensitivity, so no RPN
 * setup is sent — with the quantized note filled for PHASE 3 and the
 * planned note/bend recorded in po. The caller flushes (with the PHASE 1
 * snapshot batch), requests the recording gap (a DAW that reorders
 * same-tick ON/BEND keeps the bend first), and only then stages the
 * note-on. Nothing at all stages when hz is unrepresentable — no gap, no
 * note. */
int vm_pout_preview_stage_pitch(vm_pout *po, vm_queue *out, float hz,
                                uint8_t *note_out)
{
    if (po == NULL || out == NULL || note_out == NULL)
        return 0;
    uint8_t note = 0;
    uint16_t bend = 0;
    if (!vm_pout_quantize(hz, &note, &bend))
        return 0; /* unrepresentable: nothing staged, no gap, no note-on */
    pout_bend(out, bend); /* the 14-bit bend alone; no RPN setup */
    po->note = note; /* the PLANNED note: outstanding only at the note-on */
    po->bend = bend;
    *note_out = note;
    return 1;
}

/* PHASE 3 (the last): the note-on alone — the last output of a preview
 * start, AFTER its bend — marks the output note outstanding (echo
 * suppression and the exactly-once endings arm here). */
void vm_pout_preview_stage_note(vm_pout *po, vm_queue *out, uint8_t note)
{
    if (po == NULL || out == NULL)
        return;
    pout_note_on(out, note);
    po->active = 1;
    po->note = note;
}

int vm_pout_preview_pitch(vm_pout *po, vm_queue *out, float hz)
{
    if (po == NULL || out == NULL)
        return 0;
    uint8_t note = 0;
    uint16_t bend = 0;
    if (!vm_pout_quantize(hz, &note, &bend)) {
        (void)pout_cleanup(po, out); /* left the range: end cleanly, the
                                      * local preview keeps sounding */
        return 0;
    }
    if (!po->active)
        return pout_begin(po, out, hz); /* re-entered the range (or the first
                                         * representable pitch of a started-
                                         * but-silent output): fresh sequence */
    if (note != po->note) {
        /* nearest note changed: end the old note, then the new bend BEFORE
         * the new note-on so recorded playback never sounds a wrong pitch */
        pout_note_off(out, po->note);
        if (bend != po->bend)
            pout_bend(out, bend);
        pout_note_on(out, note);
        po->note = note;
        po->bend = bend;
        return 1;
    }
    if (bend != po->bend) {
        pout_bend(out, bend); /* same note: bend-only update */
        po->bend = bend;
    }
    return 1;
}

int vm_pout_preview_stop(vm_pout *po, vm_queue *out)
{
    if (po == NULL || out == NULL)
        return 0;
    return pout_cleanup(po, out);
}

/* Echo suppression for an external MIDI loop (see virtual_midi.h): only the
 * outstanding preview note's own channel-1 note-on/off shapes are the app's
 * own output; everything else applies. Pure and self-disarming — the arm is
 * exactly po->active, which vm_pout_preview_stop (and every other ending)
 * clears exactly once. */
int vm_pout_echo_suppress(const vm_pout *po, uint8_t status, uint8_t d1)
{
    if (po == NULL || po->active == 0)
        return 0; /* nothing outstanding: nothing of ours can come back */
    const uint8_t kind = (uint8_t)(status & 0xF0u);
    if (kind != 0x90u && kind != 0x80u)
        return 0; /* note on/off only: CC, bend and everything else is never our note output */
    if ((status & 0x0Fu) != 0x00u)
        return 0; /* the output is channel 1 only: any other channel is not ours */
    return d1 == po->note ? 1 : 0; /* a different note is not ours either */
}

/* ------------------------------------- pronunciation selection output --- */

/* The canonical IPA dictionary-127 NRPN transaction a UI selection (and a
 * preview start's snapshot) emits: the protocol's plain six-message
 * exchange, all channel 1 (0xB0) — CC99/CC98 select pronunciation 0/0, CC6
 * carries the IPA dictionary, CC38 applies the SHIFTED payload, and the
 * trailing RPN Null pair deselects afterwards (a courtesy to the stream,
 * not a terminator the decoder requires — the data applied at CC38). */
int vm_pron_select(vm_queue *out, int index)
{
    /* the SHIFTED IPA payload (canonical index + 1) must stay inside the
     * protocol's ACTUAL payload range 1..99: a receiver maps exactly those
     * values (value-1) and nothing above, so an out-of-range index would
     * only produce a dead transaction — never staged. The caller resolves
     * catalog indices through the engine first, so this only guards
     * misuse — never a partial or wrong transaction. */
    if (out == NULL || index < 0 || index > 98)
        return 0;
    (void)vm_queue_push(out, 0xB0u, 99u, 0u);    /* 1 NRPN MSB — parameter 0 */
    (void)vm_queue_push(out, 0xB0u, 98u, 0u);    /* 2 NRPN LSB — selection 0/0 */
    (void)vm_queue_push(out, 0xB0u, 6u, 127u);   /* 3 dictionary: IPA (127) */
    (void)vm_queue_push(out, 0xB0u, 38u, (uint8_t)(index + 1)); /* 4 the SHIFTED
                                  * payload (canonical index + 1) applies here */
    (void)vm_queue_push(out, 0xB0u, 101u, 127u); /* 5 RPN Null MSB */
    (void)vm_queue_push(out, 0xB0u, 100u, 127u); /* 6 RPN Null LSB */
    return 1;
}

/* --------------------------------------------------- MIDI 1 byte assembler --- */

static unsigned vm_status_need(uint8_t status)
{
    switch (status & 0xF0u) {
    case 0xC0: /* program change */
    case 0xD0: /* channel pressure */
        return 1;
    default: /* 0x8n/0x9n/0xAn/0xBn/0xEn all carry two data bytes */
        return 2;
    }
}

/* enqueue only the kinds the standalone consumes (system-common assembler
 * traffic — program changes, pressures, 0xF1..0xF3 — never enqueues) */
static void vm_parser_emit(const vm_parser *p, vm_queue *q)
{
    switch (p->msg_status & 0xF0u) {
    case 0x80: /* note off */
    case 0x90: /* note on (velocity 0 normalized by the note machine) */
    case 0xB0: /* control change (NRPN + sustain/panic CCs) */
    case 0xE0: /* pitch bend */
        (void)vm_queue_push(q, p->msg_status, p->msg[0], p->msg_need == 2 ? p->msg[1] : 0);
        break;
    default:
        break;
    }
}

void vm_parser_init(vm_parser *p)
{
    if (p == NULL)
        return;
    memset(p, 0, sizeof *p);
}

void vm_parser_bytes(vm_parser *p, vm_queue *q, const uint8_t *bytes, unsigned len)
{
    if (p == NULL || q == NULL || bytes == NULL)
        return;
    for (unsigned i = 0; i < len; i++) {
        const uint8_t x = bytes[i];
        if (p->in_sysex) {
            if (x == 0xF7)
                p->in_sysex = 0; /* running status stays dead across sysex */
            continue;
        }
        if (x < 0x80) {
            /* data byte: continues the running status or the open message */
            if (p->msg_status == 0) {
                if (p->running >= 0x80 && p->running < 0xF0) {
                    p->msg_status = p->running;
                    p->msg_need = (uint8_t)vm_status_need(p->running);
                    p->msg_len = 0;
                } else {
                    continue; /* stray data byte with no running status */
                }
            }
            p->msg[p->msg_len++] = x;
            if (p->msg_len == p->msg_need) {
                vm_parser_emit(p, q);
                p->msg_status = 0; /* running status survives completion */
                p->msg_len = 0;
            }
        } else if (x < 0xF0) {
            /* channel voice status: opens a message, abandons any partial */
            p->running = x;
            p->msg_status = x;
            p->msg_need = (uint8_t)vm_status_need(x);
            p->msg_len = 0;
        } else if (x == 0xF0) {
            /* sysex: skip everything through the terminating 0xF7 */
            p->in_sysex = 1;
            p->running = 0;
            p->msg_status = 0;
            p->msg_len = 0;
        } else if (x < 0xF8) {
            /* system common: cancels running status and any partial message;
             * 0xF1/0xF2/0xF3 carry 1/2/1 data bytes the assembler swallows */
            p->running = 0;
            p->msg_len = 0;
            if (x == 0xF7) {
                p->msg_status = 0; /* stray EOX */
            } else if (x == 0xF2) {
                p->msg_status = x;
                p->msg_need = 2;
            } else if (x == 0xF1 || x == 0xF3) {
                p->msg_status = x;
                p->msg_need = 1;
            } else {
                p->msg_status = 0; /* 0xF4..0xF6 carry no data */
            }
        } else {
            /* realtime 0xF8..0xFF: anywhere, no state change */
        }
    }
}
