/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Virtual-MIDI protocol/parser/voicing/queue logic (see virtual_midi.h for
 * the contracts). Platform-free: no CoreMIDI includes, no allocation, no IO —
 * everything operates on caller-provided fixed storage, so the focused
 * scenario tests (gui/tests/test_virtual_midi.c) exercise exactly the code
 * the standalone GUI runs.
 */

#include "virtual_midi.h"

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
