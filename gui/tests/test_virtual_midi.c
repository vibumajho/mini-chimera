/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Scenario tests for the standalone virtual-MIDI protocol/parser/queue/voice
 * logic (gui/src/virtual_midi.c — pure C: no CoreMIDI, no engine, no devices,
 * no timing, so every scenario is deterministic and runs in well under a
 * second; the 20-second runner budget is nowhere near a concern).
 *
 * Contract (Scripts/run_tests.py, same as the engine's): the executable with
 * --list prints one "name<TAB>expected_check_count" line per scenario; with a
 * scenario name it runs that one scenario and prints "CHECKS <n>", exiting 0
 * on success and 1 on any failed check.
 *
 * Build (engine-independent, so it runs before the engine catalog lands):
 *   zig build test-virtual-midi
 * (equivalently: cc -std=c11 -O2 -I gui/src gui/src/virtual_midi.c
 *                 gui/tests/test_virtual_midi.c -o virtual_midi_test)
 */
#include "virtual_midi.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int g_checks = 0;

#define CHECK(cond)                                                                          \
    do {                                                                                     \
        g_checks++;                                                                          \
        if (!(cond)) {                                                                       \
            fprintf(stderr, "FAIL (%s:%d): %s\n", __FILE__, __LINE__, #cond);                \
            exit(1);                                                                         \
        }                                                                                    \
    } while (0)

/* the two pronunciation dictionaries (values mirror chimera.h's public
 * CHIMERA_NRPN_DICTIONARY_IPA / CHIMERA_NRPN_DICTIONARY_ARPABET constants;
 * this test stays engine-independent, so it pins the values locally) */
static const uint8_t DICT_IPA = 73;
static const uint8_t DICT_ARPABET = 76;

static int feed_cc(vm_nrpn *nr, uint8_t channel, uint8_t cc, uint8_t value)
{
    vm_pronunciation discarded;
    return vm_nrpn_feed(nr, (uint8_t)(0xB0u | (channel & 0x0Fu)), cc, value, &discarded);
}

/* a CC38 whose completed transfer is captured into *out (the armed
 * dictionary persists, so successive captures need no fresh CC6) */
static int feed_value(vm_nrpn *nr, uint8_t channel, uint8_t value, vm_pronunciation *out)
{
    return vm_nrpn_feed(nr, (uint8_t)(0xB0u | (channel & 0x0Fu)), 38, value, out);
}

static void select_nrpn(vm_nrpn *nr, uint8_t channel)
{
    (void)feed_cc(nr, channel, 99, 0);
    (void)feed_cc(nr, channel, 98, 0);
}

/* one full CC6+CC38 transfer; returns 1 and fills *out on a completed
 * transfer */
static int send_dict(vm_nrpn *nr, uint8_t channel, uint8_t dict, uint8_t val,
                     vm_pronunciation *out)
{
    (void)feed_cc(nr, channel, 6, dict);
    return vm_nrpn_feed(nr, (uint8_t)(0xB0u | (channel & 0x0Fu)), 38, val, out);
}

static vm_ev EV(int32_t kind, uint8_t channel, uint8_t note)
{
    vm_ev e;
    e.kind = kind;
    e.channel = channel;
    e.note = note;
    return e;
}

static int drain_events(vm_notes *nt, vm_ev *out, int max)
{
    int n = 0;
    while (n < max) {
        out[n] = vm_notes_pop_event(nt);
        if (out[n].kind == VM_EV_NONE)
            break;
        n++;
    }
    return n;
}

/* pop everything and compare against `want` (exactly `count` events) */
static int expect_events(vm_notes *nt, const vm_ev *want, int count)
{
    vm_ev got[16];
    const int n = drain_events(nt, got, 16);
    if (n != count)
        return 0;
    for (int i = 0; i < count; i++)
        if (got[i].kind != want[i].kind || got[i].channel != want[i].channel
            || got[i].note != want[i].note)
            return 0;
    return 1;
}

static void drain_discard(vm_notes *nt)
{
    while (vm_notes_pop_event(nt).kind != VM_EV_NONE) {
    }
}

static int top_none(const vm_notes *nt)
{
    uint8_t ch = 0, note = 0;
    return vm_notes_top(nt, &ch, &note) == 0;
}

static int top_is(const vm_notes *nt, uint8_t channel, uint8_t note)
{
    uint8_t ch = 0, n = 0;
    if (vm_notes_top(nt, &ch, &n) == 0)
        return 0;
    return ch == channel && n == note;
}

/* a completed transfer must carry exactly (dictionary, value) */
static int expect_pron(const vm_pronunciation *p, uint8_t dict, uint8_t val)
{
    return p->dictionary == dict && p->value == val;
}

/* compare a drained queue message against (status, d1, d2) */
static int expect_msg(vm_queue *q, uint8_t status, uint8_t d1, uint8_t d2)
{
    uint8_t s = 0, a = 0, b = 0;
    return vm_queue_pop(q, &s, &a, &b) == 1 && s == status && a == d1 && b == d2;
}

/* ------------------------------------------------------- nrpn scenarios --- */

/* the restored dictionary/value protocol: CC99/98 selection, the CC6
 * dictionary persisting across repeated CC38 values, unknown dictionaries
 * reported but harmless, RPN Null deselecting */
static void scenario_nrpn_apply(void)
{
    vm_nrpn nr;
    vm_nrpn_init(&nr);
    vm_pronunciation p;
    CHECK(feed_cc(&nr, 0, 99, 0) == 0);                       /* 1 selection opens */
    CHECK(feed_cc(&nr, 0, 98, 0) == 0);                       /* 2 completes: nothing yet */
    CHECK(feed_cc(&nr, 0, 38, 42) == 0);                      /* 3 CC38 with no dictionary armed */
    /* the exact original ARPAbet transaction */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 65, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 65));              /* 4 CC6=76, CC38='A' */
    /* the armed dictionary persists across repeated CC38 values */
    CHECK(feed_value(&nr, 0, 66, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 66));              /* 5 */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 99, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 99));              /* 6 */
    /* a newer CC6 replaces the dictionary (IPA: the value is the index) */
    CHECK(send_dict(&nr, 0, DICT_IPA, 0, &p) == 1
          && expect_pron(&p, DICT_IPA, 0));                   /* 7 IPA index 0 */
    CHECK(feed_value(&nr, 0, 98, &p) == 1
          && expect_pron(&p, DICT_IPA, 98));                  /* 8 IPA index 98, persisted */
    /* an UNKNOWN dictionary is reported like any other: the resolver does
     * nothing, but the decoder's selection/dictionary state stays put */
    CHECK(send_dict(&nr, 0, 99, 5, &p) == 1
          && expect_pron(&p, 99, 5));                         /* 9 */
    CHECK(feed_value(&nr, 0, 77, &p) == 1
          && expect_pron(&p, 99, 77));                        /* 10 still armed */
    /* the RPN Null pair deselects (both halves, either order) */
    CHECK(feed_cc(&nr, 0, 101, 127) == 0);                    /* 11 */
    CHECK(feed_cc(&nr, 0, 100, 127) == 0);                    /* 12 */
    CHECK(send_dict(&nr, 0, DICT_IPA, 7, &p) == 0);           /* 13 deselected */
    /* a fresh selection needs a new CC6 */
    select_nrpn(&nr, 0);
    CHECK(feed_cc(&nr, 0, 38, 9) == 0);                       /* 14 dictionary must re-arm */
    CHECK(send_dict(&nr, 0, DICT_IPA, 98, &p) == 1
          && expect_pron(&p, DICT_IPA, 98));                  /* 15 no Null needed */
    /* non-CC statuses are ignored */
    CHECK(vm_nrpn_feed(&nr, 0x90, 60, 100, &p) == 0);         /* 16 */
    CHECK(vm_nrpn_feed(&nr, 0xE0, 0, 64, &p) == 0);           /* 17 */
    /* unrelated CCs do not disturb the armed dictionary */
    CHECK(feed_cc(&nr, 0, 7, 100) == 0);                      /* 18 */
    CHECK(feed_cc(&nr, 0, 74, 20) == 0);                      /* 19 */
    CHECK(feed_value(&nr, 0, 65, &p) == 1
          && expect_pron(&p, DICT_IPA, 65));                  /* 20 still armed */
}

/* selection lifecycle: Null halves in both orders, foreign NRPN/RPN,
 * unrelated CCs, fresh-selection resets */
static void scenario_nrpn_deselect(void)
{
    vm_nrpn nr;
    vm_nrpn_init(&nr);
    vm_pronunciation p;
    select_nrpn(&nr, 0);
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 21, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 21));              /* 1 */
    CHECK(feed_cc(&nr, 0, 101, 127) == 0);                    /* 2 stale Null half */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 22, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 22));              /* 3 one half: still active */
    CHECK(feed_cc(&nr, 0, 100, 127) == 0);                    /* 4 completes the Null */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 23, &p) == 0);      /* 5 deselected */
    select_nrpn(&nr, 0);
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 24, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 24));              /* 6 */
    CHECK(feed_cc(&nr, 0, 100, 127) == 0);                    /* 7 the other order */
    CHECK(feed_cc(&nr, 0, 101, 127) == 0);                    /* 8 */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 25, &p) == 0);      /* 9 deselected */
    select_nrpn(&nr, 0);
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 26, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 26));              /* 10 */
    CHECK(feed_cc(&nr, 0, 99, 3) == 0);                       /* 11 foreign NRPN MSB */
    CHECK(feed_cc(&nr, 0, 98, 0) == 0);                       /* 12 */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 27, &p) == 0);      /* 13 deselected */
    CHECK(feed_cc(&nr, 0, 98, 0) == 0);                       /* 14 CC98 without CC99=0 */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 28, &p) == 0);      /* 15 never selects */
    select_nrpn(&nr, 0);
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 29, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 29));              /* 16 */
    CHECK(feed_cc(&nr, 0, 101, 0) == 0);                      /* 17 non-null RPN value */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 30, &p) == 0);      /* 18 deselected */
    select_nrpn(&nr, 0);
    CHECK(feed_cc(&nr, 0, 6, DICT_IPA) == 0);                 /* 19 dictionary armed */
    CHECK(feed_cc(&nr, 0, 7, 100) == 0);                      /* 20 unrelated CC */
    CHECK(feed_cc(&nr, 0, 74, 20) == 0);                      /* 21 unrelated CC */
    CHECK(feed_value(&nr, 0, 31, &p) == 1
          && expect_pron(&p, DICT_IPA, 31));                  /* 22 undisturbed */
    CHECK(feed_cc(&nr, 0, 6, DICT_ARPABET) == 0);             /* 23 dictionary re-armed */
    CHECK(feed_cc(&nr, 0, 101, 127) == 0);                    /* 24 stale Null half */
    select_nrpn(&nr, 0);                                      /* fresh selection */
    CHECK(feed_cc(&nr, 0, 38, 40) == 0);                      /* 25 stale dictionary is void */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 41, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 41));              /* 26 */
    CHECK(feed_cc(&nr, 0, 100, 127) == 0);                    /* 27 lone other half */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 42, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 42));              /* 28 stale half was voided */
}

/* the 16 channel decoders are independent, dictionary/value intact */
static void scenario_nrpn_channels(void)
{
    vm_nrpn nr;
    vm_nrpn_init(&nr);
    vm_pronunciation p;
    CHECK(feed_cc(&nr, 0, 99, 0) == 0);                       /* 1 ch0 opens */
    CHECK(send_dict(&nr, 1, DICT_ARPABET, 50, &p) == 0);      /* 2 ch1 is not selected */
    CHECK(feed_cc(&nr, 1, 99, 0) == 0);                       /* 3 */
    CHECK(feed_cc(&nr, 1, 98, 0) == 0);                       /* 4 ch1 completes first */
    CHECK(send_dict(&nr, 1, DICT_ARPABET, 51, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 51));              /* 5 */
    CHECK(feed_cc(&nr, 0, 98, 0) == 0);                       /* 6 ch0 completes after */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 52, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 52));              /* 7 */
    CHECK(send_dict(&nr, 15, DICT_ARPABET, 53, &p) == 0);     /* 8 untouched channel */
    select_nrpn(&nr, 15);
    CHECK(send_dict(&nr, 15, DICT_IPA, 98, &p) == 1
          && expect_pron(&p, DICT_IPA, 98));                  /* 9 top IPA index on its own */
    CHECK(feed_cc(&nr, 1, 101, 127) == 0);                    /* 10 ch1 Null half */
    CHECK(feed_cc(&nr, 1, 100, 127) == 0);                    /* 11 */
    CHECK(send_dict(&nr, 1, DICT_ARPABET, 54, &p) == 0);      /* 12 ch1 deselected */
    select_nrpn(&nr, 0);
    CHECK(feed_cc(&nr, 3, 6, DICT_IPA) == 0);                 /* 13 other channel's CC6 */
    CHECK(feed_cc(&nr, 0, 6, DICT_ARPABET) == 0);             /* 14 */
    CHECK(feed_value(&nr, 0, 60, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 60));              /* 15 no cross-channel leak */
    /* every one of the 16 channels selects and transfers independently */
    uint8_t ch;
    for (ch = 0; ch < VM_NRPN_CHANNELS; ch++) {
        select_nrpn(&nr, ch);
        CHECK(send_dict(&nr, ch, DICT_IPA, ch, &p) == 1
              && expect_pron(&p, DICT_IPA, ch));
    }
}

/* ------------------------------------------------------- queue scenarios --- */

static void scenario_queue_fifo(void)
{
    vm_queue q;
    vm_queue_init(&q);
    uint8_t s = 0, d1 = 0, d2 = 0;
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);               /* empty */
    CHECK(vm_queue_push(&q, 0x90, 60, 100) == 0);
    CHECK(vm_queue_push(&q, 0xB0, 6, 42) == 0);
    CHECK(vm_queue_push(&q, 0x80, 60, 0) == 0);
    CHECK(expect_msg(&q, 0x90, 60, 100));
    CHECK(expect_msg(&q, 0xB0, 6, 42));
    CHECK(expect_msg(&q, 0x80, 60, 0));
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);
    CHECK(vm_queue_push(&q, 0xE0, 0, 64) == 0);
    CHECK(expect_msg(&q, 0xE0, 0, 64));
}

/* full condition drops the newest and counts it; reset restores usability */
static void scenario_queue_full(void)
{
    vm_queue q;
    vm_queue_init(&q);
    uint8_t s = 0, d1 = 0, d2 = 0;
    int pushed = 0;
    for (int i = 0; i < VM_QUEUE_CAP - 1; i++) {
        const uint8_t v = (uint8_t)(i & 0x7fu);
        pushed += (vm_queue_push(&q, 0xB0, (uint8_t)i, v) == 0);
    }
    CHECK(pushed == VM_QUEUE_CAP - 1);
    CHECK(vm_queue_push(&q, 0x90, 1, 1) == -1);               /* full: newest dropped */
    CHECK(vm_queue_dropped(&q) == 1);
    int ok = 1;
    for (int i = 0; i < VM_QUEUE_CAP - 1; i++) {
        if (vm_queue_pop(&q, &s, &d1, &d2) != 1) {
            ok = 0;
            break;
        }
        if (s != 0xB0 || d1 != (uint8_t)i || d2 != (uint8_t)(i & 0x7fu)) {
            ok = 0;
            break;
        }
    }
    CHECK(ok);
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);
    vm_queue_reset(&q);
    CHECK(vm_queue_dropped(&q) == 0);
    CHECK(vm_queue_push(&q, 0x90, 9, 9) == 0);                /* reusable after reset */
    CHECK(expect_msg(&q, 0x90, 9, 9));
}

/* ------------------------------------------------------ parser scenarios --- */

/* packet/read-callback boundaries: split messages, split running status,
 * split sysex, realtime interleaves, abandoned partials */
static void scenario_parser_packets(void)
{
    vm_parser p;
    vm_parser_init(&p);
    vm_queue q;
    vm_queue_init(&q);

    /* a message split across two packets */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x90\x3c", 2);
    uint8_t s = 0, d1 = 0, d2 = 0;
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);               /* 1 nothing completes early */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x64", 1);
    CHECK(expect_msg(&q, 0x90, 0x3c, 0x64));                  /* 2 completes next packet */

    /* running status across packets */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x40", 1);
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);               /* 3 opens via running status */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x7f", 1);
    CHECK(expect_msg(&q, 0x90, 0x40, 0x7f));                  /* 4 */

    /* a sysex split across packets: swallowed whole, running status dead */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\xf0\x7e\x01", 3);
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x02\xf7\x90\x21\x2c", 5);
    CHECK(expect_msg(&q, 0x90, 0x21, 0x2c));                  /* 5 only the note survives */
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);               /* 6 sysex data never queued */

    /* realtime bytes interleave inside a message */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x90\xfe\x28\xff\x37", 5);
    CHECK(expect_msg(&q, 0x90, 0x28, 0x37));                  /* 7 */

    /* a new status abandons a partial message */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\xb0\x07", 2);
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x90\x0a\x14", 3);
    CHECK(expect_msg(&q, 0x90, 0x0a, 0x14));                  /* 8 */
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);               /* 9 abandoned CC never emits */

    /* stray data bytes with no running status are dropped */
    vm_parser_init(&p);
    vm_parser_bytes(&p, &q, (const uint8_t *)"\x55\x66", 2);
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);               /* 10 */

    /* CC and pitch bend pass through */
    vm_parser_bytes(&p, &q, (const uint8_t *)"\xb0\x06\x2a\xe0\x00\x40", 6);
    CHECK(expect_msg(&q, 0xB0, 0x06, 0x2a));                  /* 11 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                  /* 12 */
    CHECK(vm_queue_pop(&q, &s, &d1, &d2) == 0);               /* 13 */
}

/* ------------------------------------------------------- notes scenarios --- */

/* channel identity + monophonic global last-note priority */
static void scenario_notes_mono(void)
{
    vm_notes nt;
    vm_notes_init(&nt);
    CHECK(top_none(&nt));                                      /* 1 silent */
    vm_notes_note_on(&nt, 0, 60, 100);
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 60)};
        CHECK(expect_events(&nt, w, 1));                       /* 2 */
    }
    CHECK(top_is(&nt, 0, 60));                                 /* 3 */
    vm_notes_note_on(&nt, 1, 64, 100);                         /* cross-channel legato */
    CHECK(top_is(&nt, 1, 64));                                 /* 4 */
    {
        const vm_ev w[] = {EV(VM_EV_LEGATO, 1, 64)};
        CHECK(expect_events(&nt, w, 1));                       /* 5 */
    }
    vm_notes_note_on(&nt, 1, 64, 90);                          /* same-key re-press */
    {
        const vm_ev w[] = {EV(VM_EV_START, 1, 64)};
        CHECK(expect_events(&nt, w, 1));                       /* 6 */
    }
    vm_notes_note_off(&nt, 1, 64);                             /* reveal ch0's 60 */
    CHECK(top_is(&nt, 0, 60));                                 /* 7 */
    {
        const vm_ev w[] = {EV(VM_EV_PITCH, 0, 60)};
        CHECK(expect_events(&nt, w, 1));                       /* 8 pitch-only reveal */
    }
    vm_notes_note_off(&nt, 0, 60);
    CHECK(top_none(&nt));                                      /* 9 */
    {
        const vm_ev w[] = {EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 1));                       /* 10 */
    }
    vm_notes_note_off(&nt, 0, 60);                             /* not held: nothing */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 11 */
    }
    vm_notes_note_on(&nt, 2, 72, 100);
    vm_notes_note_on(&nt, 2, 72, 0);                           /* velocity-0 = note-off */
    CHECK(top_none(&nt));                                      /* 12 */
    {
        const vm_ev w[] = {EV(VM_EV_START, 2, 72), EV(VM_EV_STOP, 2, 0)};
        CHECK(expect_events(&nt, w, 2));                       /* 13 */
    }
    /* identity: the same note number on another channel is another key */
    vm_notes_note_on(&nt, 0, 60, 100);
    vm_notes_note_on(&nt, 3, 60, 100);                         /* distinct slot; new top */
    CHECK(top_is(&nt, 3, 60));                                 /* 14 */
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 60), EV(VM_EV_LEGATO, 3, 60)};
        CHECK(expect_events(&nt, w, 2));                       /* 15 */
    }
    vm_notes_note_off(&nt, 3, 60);                             /* removes ONLY ch3's key */
    CHECK(top_is(&nt, 0, 60));                                 /* 16 */
    {
        const vm_ev w[] = {EV(VM_EV_PITCH, 0, 60)};
        CHECK(expect_events(&nt, w, 1));                       /* 17 */
    }
    vm_notes_note_off(&nt, 0, 60);
    {
        const vm_ev w[] = {EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 1));                       /* 18 */
    }
    /* an inner-key re-press jumps to the top (legato, no re-articulation) */
    vm_notes_note_on(&nt, 0, 60, 100);
    vm_notes_note_on(&nt, 1, 62, 100);
    vm_notes_note_on(&nt, 0, 60, 100);
    CHECK(top_is(&nt, 0, 60));                                 /* 19 */
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 60), EV(VM_EV_LEGATO, 1, 62),
                           EV(VM_EV_LEGATO, 0, 60)};
        CHECK(expect_events(&nt, w, 3));                       /* 20 */
    }
    vm_notes_note_off(&nt, 1, 62);                             /* top unchanged: nothing */
    CHECK(top_is(&nt, 0, 60));                                 /* 21 */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 22 */
    }
    /* no capacity drop: 20 distinct keys across channels all stay held */
    for (int i = 0; i < 20; i++)
        vm_notes_note_on(&nt, (uint8_t)(i % 16), (uint8_t)(50 + i), 100);
    CHECK(top_is(&nt, 3, 69));                                 /* 23 last press sounds */
    vm_notes_pitch_bend(&nt, 5, 0, 0);                         /* bend state + pending events */
    vm_notes_reset(&nt);                                       /* full reset (toggle-off) */
    CHECK(top_none(&nt));                                      /* 24 */
    CHECK(vm_notes_bend_semitones(&nt, 5) == 0.0f);            /* 25 bend restored */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 26 pending events cleared */
    }
}

/* per-channel CC64 sustain defers that channel's offs; pedal-up reveals once */
static void scenario_notes_sustain(void)
{
    vm_notes nt;
    vm_notes_init(&nt);
    vm_notes_sustain(&nt, 0, 127);                             /* ch0 pedal down */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 1 silent */
    }
    vm_notes_note_on(&nt, 0, 60, 100);
    vm_notes_note_off(&nt, 0, 60);                             /* deferred */
    CHECK(top_is(&nt, 0, 60));                                 /* 2 keeps sounding */
    vm_notes_note_on(&nt, 0, 64, 100);
    vm_notes_note_off(&nt, 0, 64);                             /* deferred */
    CHECK(top_is(&nt, 0, 64));                                 /* 3 */
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 60), EV(VM_EV_LEGATO, 0, 64)};
        CHECK(expect_events(&nt, w, 2));                       /* 4 */
    }
    /* ch1 is NOT pedaled: its note-off releases immediately */
    vm_notes_note_on(&nt, 1, 67, 100);
    vm_notes_note_off(&nt, 1, 67);
    CHECK(top_is(&nt, 0, 64));                                 /* 5 */
    {
        const vm_ev w[] = {EV(VM_EV_LEGATO, 1, 67), EV(VM_EV_PITCH, 0, 64)};
        CHECK(expect_events(&nt, w, 2));                       /* 6 */
    }
    vm_notes_sustain(&nt, 0, 0);                               /* ch0 pedal up: both go */
    CHECK(top_none(&nt));                                      /* 7 */
    {
        const vm_ev w[] = {EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 1));                       /* 8 one reveal */
    }
    /* pedal independence: only ch1 is pedaled, so ch0's off is immediate */
    vm_notes_sustain(&nt, 1, 127);
    vm_notes_note_on(&nt, 0, 60, 100);
    vm_notes_note_off(&nt, 0, 60);
    CHECK(top_none(&nt));                                      /* 9 */
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 60), EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 2));                       /* 10 */
    }
}

/* per-channel pitch bend: only the sounding key's channel bends the voice */
static void scenario_notes_bend(void)
{
    vm_notes nt;
    vm_notes_init(&nt);
    CHECK(vm_notes_bend_semitones(&nt, 0) == 0.0f);            /* 1 centered */
    vm_notes_pitch_bend(&nt, 0, 0, 0);                         /* full low */
    CHECK(vm_notes_bend_semitones(&nt, 0) < -1.99f);           /* 2 */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 3 silent: stored only */
    }
    vm_notes_pitch_bend(&nt, 0, 127, 127);                     /* full high */
    CHECK(vm_notes_bend_semitones(&nt, 0) > 1.99f);            /* 4 */
    vm_notes_note_on(&nt, 0, 60, 100);
    vm_notes_pitch_bend(&nt, 0, 0, 64);                        /* center while sounding */
    CHECK(vm_notes_bend_semitones(&nt, 0) == 0.0f);            /* 5 */
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 60), EV(VM_EV_PITCH, 0, 60)};
        CHECK(expect_events(&nt, w, 2));                       /* 6 */
    }
    /* another channel's wheel changes only its own bend: stored, no event,
     * no voice change */
    vm_notes_pitch_bend(&nt, 4, 0, 0);
    CHECK(vm_notes_bend_semitones(&nt, 4) < -1.99f);           /* 7 */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 8 no event */
    }
    vm_notes_note_on(&nt, 4, 70, 100);                         /* new top on ch4 */
    {
        const vm_ev w[] = {EV(VM_EV_LEGATO, 4, 70)};
        CHECK(expect_events(&nt, w, 1));                       /* 9 */
    }
    vm_notes_pitch_bend(&nt, 4, 0, 64);                        /* the sounding key's own wheel */
    CHECK(vm_notes_bend_semitones(&nt, 4) == 0.0f);            /* 10 */
    {
        const vm_ev w[] = {EV(VM_EV_PITCH, 4, 70)};
        CHECK(expect_events(&nt, w, 1));                       /* 11 event carries ch4 */
    }
    vm_notes_pitch_bend(&nt, 0, 127, 127);                     /* ch0 back to full high */
    vm_notes_pitch_bend(&nt, 4, 0, 0);                         /* ch4's own wheel low again */
    CHECK(vm_notes_bend_semitones(&nt, 4) < -1.99f);           /* 12 */
    {
        const vm_ev w[] = {EV(VM_EV_PITCH, 4, 70)};
        CHECK(expect_events(&nt, w, 1));                       /* 13 the sounding key's wheel */
    }
    /* CC123 clears the channel's key but keeps its bend; the other
     * channel's key and bend survive untouched */
    vm_notes_all_notes_off(&nt, 4);
    CHECK(top_is(&nt, 0, 60));                                 /* 14 ch0's key survives */
    CHECK(vm_notes_bend_semitones(&nt, 4) < -1.99f);           /* 15 bend kept */
    CHECK(vm_notes_bend_semitones(&nt, 0) > 1.99f);            /* 16 ch0 untouched */
    {
        const vm_ev w[] = {EV(VM_EV_PITCH, 0, 60)};
        CHECK(expect_events(&nt, w, 1));                       /* 17 reveal */
    }
    vm_notes_all_notes_off(&nt, 0);
    CHECK(top_none(&nt));                                      /* 18 */
    {
        const vm_ev w[] = {EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 1));                       /* 19 */
    }
}

/* per-channel CC123 semantics (CC120 panic is the caller's unconditional
 * path — vm_owner_panic plus a whole-state vm_notes_reset — and is covered
 * by the owner machine) and the bounded event ring */
static void scenario_notes_cc123(void)
{
    vm_notes nt;
    vm_notes_init(&nt);
    vm_notes_all_notes_off(&nt, 0);                            /* nothing sounding */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 1 silent */
    }
    vm_notes_note_on(&nt, 0, 60, 100);
    drain_discard(&nt);
    vm_notes_sustain(&nt, 0, 127);
    vm_notes_all_notes_off(&nt, 0);                            /* CC123: notes + pedal */
    CHECK(top_none(&nt));                                      /* 2 */
    {
        const vm_ev w[] = {EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 1));                       /* 3 */
    }
    vm_notes_note_on(&nt, 1, 64, 100);
    vm_notes_note_off(&nt, 1, 64);                             /* ch1 pedal untouched */
    CHECK(top_none(&nt));                                      /* 4 */
    {
        const vm_ev w[] = {EV(VM_EV_START, 1, 64), EV(VM_EV_STOP, 1, 0)};
        CHECK(expect_events(&nt, w, 2));                       /* 5 */
    }
    /* CC123 on one channel leaves another channel's held key sounding */
    vm_notes_note_on(&nt, 0, 60, 100);
    drain_discard(&nt);
    vm_notes_note_on(&nt, 2, 70, 100);                         /* top on ch2 */
    vm_notes_all_notes_off(&nt, 0);                            /* ch0's 60 goes */
    CHECK(top_is(&nt, 2, 70));                                 /* 6 */
    {
        const vm_ev w[] = {EV(VM_EV_LEGATO, 2, 70)};
        CHECK(expect_events(&nt, w, 1));                       /* 7 top unchanged: no reveal */
    }
    /* CC123 keeps bends; a non-sounding channel's wheel is stored silently */
    vm_notes_pitch_bend(&nt, 0, 0, 0);
    CHECK(vm_notes_bend_semitones(&nt, 0) < -1.99f);           /* 8 */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 9 no event */
    }
    vm_notes_all_notes_off(&nt, 0);                            /* ch0 holds nothing */
    CHECK(vm_notes_bend_semitones(&nt, 0) < -1.99f);           /* 10 bend kept */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 11 no voice change */
    }
    /* CC123 on the sounding channel stops the voice */
    vm_notes_note_on(&nt, 2, 55, 100);                         /* legato on ch2 */
    vm_notes_all_notes_off(&nt, 2);                            /* clears 55 AND 70 */
    CHECK(top_none(&nt));                                      /* 12 */
    {
        const vm_ev w[] = {EV(VM_EV_LEGATO, 2, 55), EV(VM_EV_STOP, 2, 0)};
        CHECK(expect_events(&nt, w, 2));                       /* 13 */
    }
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                       /* 14 drained clean */
    }
    /* the event ring stays bounded: exactly VM_EVENTS_CAP pop out, then NONE */
    vm_notes_note_on(&nt, 0, 60, 100);
    for (int i = 0; i < VM_EVENTS_CAP; i++)
        vm_notes_pitch_bend(&nt, 0, (uint8_t)(i & 0x7fu), 64);
    int n = 0;
    while (vm_notes_pop_event(&nt).kind != VM_EV_NONE)
        n++;
    CHECK(n == VM_EVENTS_CAP);                                 /* 15 */
}

/* ------------------------------------------------ ownership arbitration --- */

/* The AU's preview/voice ownership machine: preview take-over, MIDI
 * take-over, stale mouse releases, resume-vs-stop on release, panic, and
 * engine death. The Zig layer performs the engine calls these directives
 * describe; this scenario pins the decisions themselves. */
static void scenario_owner_arbitration(void)
{
    vm_owner o;
    vm_owner_init(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_NONE);                    /* 1 silent */
    /* a silent preview start, then a plain release stops */
    vm_owner_preview_start(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_PREVIEW);                 /* 2 */
    CHECK(vm_owner_preview_stop(&o, 0) == VM_OWNER_STOP);        /* 3 */
    CHECK(vm_owner_get(&o) == VM_OWNER_NONE);                    /* 4 */
    /* a MIDI take-over cancels the preview; the physically-later mouse
     * release must be a no-op that leaves MIDI ownership intact */
    vm_owner_preview_start(&o);
    vm_owner_midi_take(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_MIDI);                    /* 5 */
    CHECK(vm_owner_preview_stop(&o, 1) == VM_OWNER_NOOP);        /* 6 stale release */
    CHECK(vm_owner_get(&o) == VM_OWNER_MIDI);                    /* 7 owner kept */
    CHECK(vm_owner_preview_stop(&o, 0) == VM_OWNER_NOOP);        /* 8 */
    /* a preview stop while preview owns resumes held keys */
    vm_owner_preview_start(&o);
    CHECK(vm_owner_preview_stop(&o, 1) == VM_OWNER_RESUME);      /* 9 */
    CHECK(vm_owner_get(&o) == VM_OWNER_MIDI);                    /* 10 */
    /* a preview stop with no keys stops */
    vm_owner_preview_start(&o);
    CHECK(vm_owner_preview_stop(&o, 0) == VM_OWNER_STOP);        /* 11 */
    CHECK(vm_owner_get(&o) == VM_OWNER_NONE);                    /* 12 */
    /* panic cancels the preview; the stale release stays a no-op */
    vm_owner_preview_start(&o);
    vm_owner_panic(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_NONE);                    /* 13 */
    CHECK(vm_owner_preview_stop(&o, 1) == VM_OWNER_NOOP);        /* 14 */
    /* a voice that starts after the panic belongs to MIDI and survives
     * the stale mouse release */
    vm_owner_midi_take(&o);
    CHECK(vm_owner_preview_stop(&o, 1) == VM_OWNER_NOOP);        /* 15 */
    CHECK(vm_owner_get(&o) == VM_OWNER_MIDI);                    /* 16 */
    /* a fresh mouse press regains the preview over a MIDI-owned voice */
    vm_owner_preview_start(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_PREVIEW);                 /* 17 */
    CHECK(vm_owner_preview_stop(&o, 1) == VM_OWNER_RESUME);      /* 18 */
    /* an applied MIDI STOP empties the stack: ownership returns to NONE, so
     * a later manual pitch edit applies directly instead of being stashed
     * for a preview */
    vm_owner_midi_take(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_MIDI);                    /* 19 */
    vm_owner_midi_stop(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_NONE);                    /* 20 silent again */
    CHECK(vm_owner_preview_stop(&o, 1) == VM_OWNER_NOOP);        /* 21 stale release */
    /* engine death (non-finite reset / shutdown) clears any state */
    vm_owner_midi_take(&o);
    vm_owner_reset(&o);
    CHECK(vm_owner_get(&o) == VM_OWNER_NONE);                    /* 22 */
    CHECK(vm_owner_preview_stop(&o, 1) == VM_OWNER_NOOP);        /* 23 */
}

/* ---------------------------------------------------------------- the list --- */

static const struct {
    const char *name;
    int expected;
    void (*fn)(void);
} SCENARIOS[] = {
    {"nrpn_apply", 20, scenario_nrpn_apply},
    {"nrpn_deselect", 28, scenario_nrpn_deselect},
    {"nrpn_channels", 31, scenario_nrpn_channels},
    {"queue_fifo", 10, scenario_queue_fifo},
    {"queue_full", 8, scenario_queue_full},
    {"parser_packets", 13, scenario_parser_packets},
    {"notes_mono", 26, scenario_notes_mono},
    {"notes_sustain", 10, scenario_notes_sustain},
    {"notes_bend", 19, scenario_notes_bend},
    {"notes_cc123", 15, scenario_notes_cc123},
    {"owner_arbitration", 23, scenario_owner_arbitration},
};

int main(int argc, char **argv)
{
    unsigned i;
    if (argc >= 2 && strcmp(argv[1], "--list") == 0) {
        for (i = 0; i < sizeof SCENARIOS / sizeof SCENARIOS[0]; i++)
            printf("%s\t%d\n", SCENARIOS[i].name, SCENARIOS[i].expected);
        return 0;
    }
    if (argc != 2) {
        fprintf(stderr, "usage: %s <scenario>|--list\n", argv[0]);
        return 2;
    }
    for (i = 0; i < sizeof SCENARIOS / sizeof SCENARIOS[0]; i++)
        if (strcmp(SCENARIOS[i].name, argv[1]) == 0) {
            SCENARIOS[i].fn();
            printf("CHECKS %d\n", g_checks);
            return 0;
        }
    fprintf(stderr, "unknown scenario: %s\n", argv[1]);
    return 2;
}
