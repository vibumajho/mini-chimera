/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Scenario tests for the standalone virtual-MIDI protocol/parser/queue/
 * voice/ownership/output-planner logic (gui/src/virtual_midi.c — pure C: no
 * CoreMIDI, no engine, no devices, no timing, so every scenario is
 * deterministic and runs in well under a second; the 20-second runner
 * budget is nowhere near a concern).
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

#include <math.h>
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
 * this test stays engine-independent, so it pins the values locally) and the
 * retired placeholder's dictionary (0 — the placeholder transaction is gone;
 * an UNKNOWN dictionary to the resolver, so old recordings that still carry
 * its pair replay as harmless no-ops; the shifted IPA payload's value 0 is
 * likewise unused and never a phoneme) */
static const uint8_t DICT_IPA = 127;
static const uint8_t DICT_ARPABET = 76;
static const uint8_t DICT_NULL = 0;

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

/* nothing left in a staged-output queue */
static int queue_empty(vm_queue *q)
{
    uint8_t s = 0, a = 0, b = 0;
    return vm_queue_pop(q, &s, &a, &b) == 0;
}

/* pop everything, return the count (order-sensitive expectations use
 * expect_msg instead) */
static int drain_msgs(vm_queue *q)
{
    uint8_t s = 0, a = 0, b = 0;
    int n = 0;
    while (vm_queue_pop(q, &s, &a, &b) == 1)
        n++;
    return n;
}

/* float compare with a small tolerance: decode/bend expectations sit a
 * rounding step away from the exact formula */
static int near_eq(float a, float b)
{
    const float diff = a - b;
    return diff < 1e-4f && diff > -1e-4f;
}

/* the spec's bend formula: 8192 + (exact position - note) * 4096, rounded */
static int want_bend(float hz, int note)
{
    const float exact = 69.0f + 12.0f * log2f(hz / 440.0f);
    return (int)(8192.0f + (exact - (float)note) * 4096.0f + 0.5f);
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
    /* the exact original ARPAbet transaction (dictionary 76's one-letter
     * byte values are unchanged by the IPA payload shift) */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 65, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 65));              /* 4 CC6=76, CC38='A' */
    /* the armed dictionary persists across repeated CC38 values */
    CHECK(feed_value(&nr, 0, 66, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 66));              /* 5 */
    CHECK(send_dict(&nr, 0, DICT_ARPABET, 99, &p) == 1
          && expect_pron(&p, DICT_ARPABET, 99));              /* 6 */
    /* a newer CC6 replaces the dictionary (dictionary 127's SHIFTED payload:
     * value 0 is unused/invalid and never a phoneme, values 1..99 the catalog
     * index + 1 — the decoder stays payload-agnostic and reports it all) */
    CHECK(send_dict(&nr, 0, DICT_IPA, 0, &p) == 1
          && expect_pron(&p, DICT_IPA, 0));                   /* 7 the unused zero payload reported */
    CHECK(feed_value(&nr, 0, 99, &p) == 1
          && expect_pron(&p, DICT_IPA, 99));                  /* 8 top shifted payload, persisted */
    /* the RETIRED placeholder's dictionary (0 — an unknown dictionary today,
     * but old recordings still carry its pair): reported like any completed
     * transfer — the resolver's deliberate no-op */
    CHECK(send_dict(&nr, 0, DICT_NULL, 0, &p) == 1
          && expect_pron(&p, DICT_NULL, 0));                  /* 9 */
    CHECK(feed_value(&nr, 0, 5, &p) == 1
          && expect_pron(&p, DICT_NULL, 5));                  /* 10 still armed */
    /* an UNKNOWN dictionary is reported like any other: the resolver does
     * nothing, but the decoder's selection/dictionary state stays put */
    CHECK(send_dict(&nr, 0, 99, 5, &p) == 1
          && expect_pron(&p, 99, 5));                         /* 11 */
    CHECK(feed_value(&nr, 0, 77, &p) == 1
          && expect_pron(&p, 99, 77));                        /* 12 still armed */
    /* the RPN Null pair deselects (both halves, either order) */
    CHECK(feed_cc(&nr, 0, 101, 127) == 0);                    /* 13 */
    CHECK(feed_cc(&nr, 0, 100, 127) == 0);                    /* 14 */
    CHECK(send_dict(&nr, 0, DICT_IPA, 7, &p) == 0);           /* 15 deselected */
    /* a fresh selection needs a new CC6 */
    select_nrpn(&nr, 0);
    CHECK(feed_cc(&nr, 0, 38, 9) == 0);                       /* 16 dictionary must re-arm */
    CHECK(send_dict(&nr, 0, DICT_IPA, 98, &p) == 1
          && expect_pron(&p, DICT_IPA, 98));                  /* 17 no Null needed */
    /* non-CC statuses are ignored */
    CHECK(vm_nrpn_feed(&nr, 0x90, 60, 100, &p) == 0);         /* 18 */
    CHECK(vm_nrpn_feed(&nr, 0xE0, 0, 64, &p) == 0);           /* 19 */
    /* unrelated CCs do not disturb the armed dictionary */
    CHECK(feed_cc(&nr, 0, 7, 100) == 0);                      /* 20 */
    CHECK(feed_cc(&nr, 0, 74, 20) == 0);                      /* 21 */
    CHECK(feed_value(&nr, 0, 65, &p) == 1
          && expect_pron(&p, DICT_IPA, 65));                  /* 22 still armed */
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

/* ------------------------------------------------- parameter CC mapping --- */

/* the fixed principal-approved mapping: engine 0..11 -> CC20..31 and
 * 12..28 -> CC102..118, invertible, with every protocol/sustain/panic CC
 * and everything outside the two bands unmapped */
static void scenario_param_map(void)
{
    CHECK(vm_param_cc(0) == 20);                                 /* 1 gender */
    CHECK(vm_param_cc(1) == 21);                                 /* 2 age */
    CHECK(vm_param_cc(11) == 31);                                /* 3 brightness ends band 1 */
    CHECK(vm_param_cc(12) == 102);                               /* 4 jaw starts band 2 */
    CHECK(vm_param_cc(20) == 110);                               /* 5 lip_protrusion */
    CHECK(vm_param_cc(28) == 118);                               /* 6 dorsum ends band 2 */
    CHECK(vm_param_cc(-1) == -1);                                /* 7 out of range low */
    CHECK(vm_param_cc(29) == -1);                                /* 8 out of range high (count 29) */
    /* the full sweep, both directions */
    int ok_low = 1, ok_high = 1;
    for (int p = 0; p <= 11; p++)
        ok_low = ok_low && vm_param_cc(p) == 20 + p
                 && vm_param_from_cc(20 + p) == p;
    for (int p = 12; p <= 28; p++)
        ok_high = ok_high && vm_param_cc(p) == 90 + p
                  && vm_param_from_cc(90 + p) == p;
    CHECK(ok_low);                                               /* 9 */
    CHECK(ok_high);                                              /* 10 */
    /* every CC outside the two mapped bands is unmapped */
    int ok_unmapped = 1;
    for (int cc = 0; cc <= 127; cc++) {
        const int mapped = (cc >= 20 && cc <= 31) || (cc >= 102 && cc <= 118);
        if ((vm_param_from_cc(cc) >= 0) != mapped)
            ok_unmapped = 0;
    }
    CHECK(ok_unmapped);                                          /* 11 */
    /* the named controllers the protocol already owns never map */
    CHECK(vm_param_from_cc(6) == -1);                            /* 12 data entry dictionary */
    CHECK(vm_param_from_cc(38) == -1);                           /* 13 data entry value */
    CHECK(vm_param_from_cc(64) == -1);                           /* 14 sustain */
    CHECK(vm_param_from_cc(98) == -1);                           /* 15 NRPN LSB */
    CHECK(vm_param_from_cc(99) == -1);                           /* 16 NRPN MSB */
    CHECK(vm_param_from_cc(100) == -1);                          /* 17 RPN LSB */
    CHECK(vm_param_from_cc(101) == -1);                          /* 18 RPN MSB */
    CHECK(vm_param_from_cc(120) == -1);                          /* 19 all sound off */
    CHECK(vm_param_from_cc(123) == -1);                          /* 20 all notes off */
    CHECK(vm_param_from_cc(19) == -1);                           /* 21 band 1 edge */
    CHECK(vm_param_from_cc(32) == -1);                           /* 22 band 1 edge */
    CHECK(vm_param_from_cc(119) == -1);                          /* 23 band 2 edge */
    CHECK(vm_param_from_cc(-1) == -1);                           /* 24 */
    CHECK(vm_param_from_cc(128) == -1);                          /* 25 */
    /* emission: one channel-1 CC per mapped parameter, nothing otherwise */
    vm_queue q;
    vm_queue_init(&q);
    vm_param_emit(&q, 0, 64);
    CHECK(expect_msg(&q, 0xB0, 20, 64));                         /* 26 */
    vm_param_emit(&q, 28, 127);
    CHECK(expect_msg(&q, 0xB0, 118, 127));                       /* 27 */
    vm_param_emit(&q, 29, 100);                                  /* unmapped: nothing */
    vm_param_emit(&q, -1, 100);                                  /* unmapped: nothing */
    vm_param_emit(&q, 12, 5);
    CHECK(expect_msg(&q, 0xB0, 102, 5));                         /* 28 */
    CHECK(queue_empty(&q));                                      /* 29 */
}

/* ------------------------------------------------ value conversion math --- */

/* encode = round+clamp((v-min)/(max-min)*127), decode = min + v/127*(max-min):
 * endpoints exact, midpoints round half up, out-of-range/non-finite clamp,
 * degenerate ranges only mean min, decode is monotonic and round-trips */
static void scenario_param_convert(void)
{
    CHECK(vm_param_encode(0.0f, 1.0f, 0.0f) == 0);               /* 1 min */
    CHECK(vm_param_encode(0.0f, 1.0f, 1.0f) == 127);             /* 2 max */
    CHECK(vm_param_encode(0.0f, 1.0f, 0.5f) == 64);              /* 3 63.5 rounds up */
    CHECK(vm_param_encode(-1.0f, 1.0f, 0.0f) == 64);             /* 4 shifted middle */
    CHECK(vm_param_encode(-1.0f, 1.0f, -1.0f) == 0);             /* 5 */
    CHECK(vm_param_encode(-1.0f, 1.0f, 1.0f) == 127);            /* 6 */
    CHECK(vm_param_encode(0.0f, 20.0f, 10.0f) == 64);            /* 7 pressure middle */
    CHECK(vm_param_encode(0.0f, 20.0f, 0.0f) == 0);              /* 8 */
    CHECK(vm_param_encode(0.0f, 20.0f, 20.0f) == 127);           /* 9 */
    CHECK(vm_param_encode(-0.1f, 2.6f, -0.1f) == 0);             /* 10 jaw min */
    CHECK(vm_param_encode(-0.1f, 2.6f, 2.6f) == 127);            /* 11 jaw max */
    CHECK(vm_param_encode(0.0f, 1.0f, -5.0f) == 0);              /* 12 below clamps low */
    CHECK(vm_param_encode(0.0f, 1.0f, 7.0f) == 127);             /* 13 above clamps high */
    CHECK(vm_param_encode(0.0f, 1.0f, 0.0f / 0.0f) == 0);        /* 14 NaN -> 0 */
    CHECK(vm_param_encode(0.0f, 1.0f, 1.0f / 0.0f) == 127);      /* 15 +inf -> 127 */
    CHECK(vm_param_encode(0.0f, 1.0f, -1.0f / 0.0f) == 0);       /* 16 -inf -> 0 */
    CHECK(vm_param_encode(0.5f, 0.5f, 0.7f) == 0);               /* 17 degenerate */
    CHECK(vm_param_encode(0.5f, 0.2f, 0.3f) == 0);               /* 18 inverted */
    CHECK(near_eq(vm_param_decode(0.0f, 1.0f, 0), 0.0f));        /* 19 */
    CHECK(near_eq(vm_param_decode(0.0f, 1.0f, 127), 1.0f));      /* 20 */
    CHECK(near_eq(vm_param_decode(0.0f, 1.0f, 64), 64.0f / 127.0f)); /* 21 */
    CHECK(near_eq(vm_param_decode(-1.0f, 1.0f, 64),
                  -1.0f + (64.0f / 127.0f) * 2.0f));             /* 22 */
    CHECK(near_eq(vm_param_decode(-0.1f, 2.6f, 127), 2.6f));     /* 23 */
    CHECK(vm_param_decode(0.5f, 0.5f, 90) == 0.5f);              /* 24 degenerate -> min */
    CHECK(vm_param_decode(0.5f, 0.2f, 10) == 0.5f);              /* 25 inverted -> min */
    /* monotonic across the whole byte span and losslessly round-tripping */
    float prev = -1.0f;
    int mono = 1, rt = 1;
    for (int v = 0; v <= 127; v++) {
        const float d = vm_param_decode(0.0f, 20.0f, (uint8_t)v);
        mono = mono && d >= prev;
        prev = d;
        rt = rt && vm_param_encode(0.0f, 20.0f, d) == (uint8_t)v;
    }
    CHECK(mono);                                                 /* 26 */
    CHECK(rt);                                                   /* 27 */
    /* interior bytes stay strictly inside the range */
    CHECK(vm_param_decode(0.1f, 14.0f, 1) > 0.1f);               /* 28 */
    CHECK(vm_param_decode(0.1f, 14.0f, 126) < 14.0f);            /* 29 */
}

/* --------------------------------------------------- preview note output --- */

/* note math/quantization anchors and boundaries (the exact +2-semitone
 * boundary refused, just-under accepted), then the exact event order
 * of an accepted preview start (bend + note-on — no RPN setup: receivers
 * keep their own standard ±2 range), a repeated start (old note ends
 * first) and an unrepresentable repeated start (cleanup only, never a
 * wrong note) */
static void scenario_pout_start(void)
{
    vm_pout po;
    vm_queue q;
    vm_pout_init(&po);
    vm_queue_init(&q);
    uint8_t note = 0;
    uint16_t bend = 0;
    /* pure power-of-two ratios of 440 land on exact notes, centered bend */
    CHECK(vm_pout_quantize(440.0f, &note, &bend));               /* 1 */
    CHECK(note == 69 && bend == 8192);                           /* 2 A4 */
    CHECK(vm_pout_quantize(880.0f, &note, &bend)
          && note == 81 && bend == 8192);                        /* 3 */
    CHECK(vm_pout_quantize(220.0f, &note, &bend)
          && note == 57 && bend == 8192);                        /* 4 */
    CHECK(vm_pout_quantize(13.75f, &note, &bend)
          && note == 9 && bend == 8192);                         /* 5 440/32 */
    /* a non-exact pitch quantizes to the nearest note + the fractional bend */
    CHECK(vm_pout_quantize(450.0f, &note, &bend));               /* 6 */
    CHECK(note == 69);                                           /* 7 */
    {
        const int want = want_bend(450.0f, 69);
        CHECK((int)bend >= want - 2 && (int)bend <= want + 2);   /* 8 */
    }
    /* just under the exact +2 boundary: still representable, note 127 with
     * a near-max bend */
    CHECK(vm_pout_quantize(14079.0f, &note, &bend));             /* 9 */
    CHECK(note == 127 && bend > 16370 && bend <= 16383);         /* 10 */
    /* the exact +2 boundary (14080 Hz: raw bend 16384) is refused — a
     * clamping would change the pitch, so no standards-correct note-plus-
     * bend representation exists (Swift PreviewNoteMIDI parity) */
    CHECK(!vm_pout_quantize(14080.0f, &note, &bend));            /* 11 440*32 */
    /* the low side: 8 Hz is representable near note 0 */
    CHECK(vm_pout_quantize(8.0f, &note, &bend));                 /* 12 */
    CHECK(note == 0 && bend < 8192 && bend > 6000);              /* 13 */
    /* beyond ±2 semitones of every note 0..127: refused outright */
    CHECK(!vm_pout_quantize(15000.0f, &note, &bend));            /* 14 */
    CHECK(!vm_pout_quantize(7.0f, &note, &bend));                /* 15 */
    CHECK(!vm_pout_quantize(6.875f, &note, &bend));              /* 16 440/64: exact -3 */
    CHECK(!vm_pout_quantize(0.0f, &note, &bend));                /* 17 */
    CHECK(!vm_pout_quantize(-440.0f, &note, &bend));             /* 18 */
    CHECK(!vm_pout_quantize(1.0f / 0.0f, &note, &bend));         /* 19 inf */
    CHECK(!vm_pout_quantize(0.0f / 0.0f, &note, &bend));         /* 20 NaN */
    /* the FULL atomic start sequence, in order, all channel 1: the bend
     * (NO RPN setup — receivers keep their own standard ±2 range) then the
     * note-on */
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);          /* 21 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 22 bend 8192 LSB,MSB */
    CHECK(expect_msg(&q, 0x90, 69, 127));                        /* 23 note-on vel 127 */
    CHECK(queue_empty(&q));                                      /* 24 nothing else */
    CHECK(vm_pout_active(&po));                                  /* 25 */
    CHECK(po.note == 69 && po.bend == 8192);                     /* 26 state recorded */
    /* a repeated preview start ends the OLD note first, exactly once */
    CHECK(vm_pout_preview_start(&po, &q, 880.0f) == 1);          /* 27 */
    CHECK(expect_msg(&q, 0x80, 69, 0));                          /* 28 old note off */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 29 bend center */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 30 new bend */
    CHECK(expect_msg(&q, 0x90, 81, 127));                        /* 31 */
    CHECK(queue_empty(&q));                                      /* 32 */
    /* an unrepresentable repeated start cleans up and then sends NOTHING */
    CHECK(vm_pout_preview_start(&po, &q, 7.0f) == 0);            /* 33 */
    CHECK(expect_msg(&q, 0x80, 81, 0));                          /* 34 exactly-one off */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 35 center */
    CHECK(queue_empty(&q));                                      /* 36 no wrong note */
    CHECK(!vm_pout_active(&po));                                 /* 37 */
    /* a stale stop with nothing outstanding emits nothing */
    CHECK(vm_pout_preview_stop(&po, &q) == 0);                   /* 38 */
    CHECK(queue_empty(&q));                                      /* 39 */
}

/* live pitch edits on the sounding preview: bend-only updates, note
 * changes (off -> bend -> on), the top of the representable range, the
 * refused exact +2 boundary and re-entry (a re-entry is the plain bend +
 * note-on — no RPN setup) */
static void scenario_pout_live(void)
{
    vm_pout po;
    vm_queue q;
    vm_pout_init(&po);
    vm_queue_init(&q);
    uint8_t s = 0, a = 0, b = 0;
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);          /* 1 */
    CHECK(drain_msgs(&q) == 2);                                  /* 2 bend + note-on */
    /* a small edit on the SAME note re-bends only */
    CHECK(vm_pout_preview_pitch(&po, &q, 450.0f) == 1);          /* 3 */
    CHECK(vm_queue_pop(&q, &s, &a, &b) == 1);                    /* 4 */
    CHECK(s == 0xE0);                                            /* 5 */
    {
        const int want = want_bend(450.0f, 69);
        const int got = (int)a | ((int)b << 7);
        CHECK(got >= want - 2 && got <= want + 2);               /* 6 */
    }
    CHECK(queue_empty(&q));                                      /* 7 no note-off/on */
    CHECK(po.note == 69);                                        /* 8 note unchanged */
    /* the same quantized bend again: nothing (already sent) */
    CHECK(vm_pout_preview_pitch(&po, &q, 450.0f) == 1);          /* 9 */
    CHECK(queue_empty(&q));                                      /* 10 */
    /* a nearest-note change: old note off, new bend, new note on */
    CHECK(vm_pout_preview_pitch(&po, &q, 880.0f) == 1);          /* 11 */
    CHECK(expect_msg(&q, 0x80, 69, 0));                          /* 12 old note off */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 13 new bend (8192) */
    CHECK(expect_msg(&q, 0x90, 81, 127));                        /* 14 bend BEFORE the on */
    CHECK(queue_empty(&q));                                      /* 15 */
    CHECK(po.note == 81);                                        /* 16 */
    /* another same-note bend update */
    CHECK(vm_pout_preview_pitch(&po, &q, 900.0f) == 1);          /* 17 */
    CHECK(vm_queue_pop(&q, &s, &a, &b) == 1);                    /* 18 */
    CHECK(s == 0xE0);                                            /* 19 */
    {
        const int want = want_bend(900.0f, 81);
        const int got = (int)a | ((int)b << 7);
        CHECK(got >= want - 2 && got <= want + 2);               /* 20 */
    }
    CHECK(queue_empty(&q));                                      /* 21 */
    /* up to the top of the range: 14079 Hz (just under the exact +2
     * boundary) is still representable — note 127 with a near-max bend */
    CHECK(vm_pout_preview_pitch(&po, &q, 14079.0f) == 1);        /* 22 */
    CHECK(expect_msg(&q, 0x80, 81, 0));                          /* 23 old note off */
    CHECK(vm_queue_pop(&q, &s, &a, &b) == 1);                    /* 24 */
    CHECK(s == 0xE0);                                            /* 25 */
    {
        const int want = want_bend(14079.0f, 127);
        const int got = (int)a | ((int)b << 7);
        CHECK(got >= want - 2 && got <= want + 2 && got <= 16383); /* 26 */
    }
    CHECK(expect_msg(&q, 0x90, 127, 127));                       /* 27 bend BEFORE the on */
    CHECK(queue_empty(&q));                                      /* 28 */
    CHECK(po.note == 127);                                       /* 29 */
    /* the exact +2 boundary (14080 Hz: raw bend 16384) is refused: a
     * clean ending, never a clamped wrong pitch */
    CHECK(vm_pout_preview_pitch(&po, &q, 14080.0f) == 0);        /* 30 */
    CHECK(expect_msg(&q, 0x80, 127, 0));                         /* 31 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 32 center */
    CHECK(queue_empty(&q));                                      /* 33 */
    CHECK(!vm_pout_active(&po));                                 /* 34 */
    /* further edits while out of range stay silent */
    CHECK(vm_pout_preview_pitch(&po, &q, 6.0f) == 0);            /* 35 */
    CHECK(queue_empty(&q));                                      /* 36 */
    /* re-entering the range begins a fresh sequence: bend + note-on */
    CHECK(vm_pout_preview_pitch(&po, &q, 440.0f) == 1);          /* 37 */
    CHECK(drain_msgs(&q) == 2);                                  /* 38 */
    CHECK(vm_pout_active(&po));                                  /* 39 */
    CHECK(po.note == 69 && po.bend == 8192);                     /* 40 */
}

/* exactly-once endings: normal release, the take-over cleanup (with no echo
 * of the incoming note), stale/duplicate stops, and reset semantics */
static void scenario_pout_cleanup(void)
{
    vm_pout po;
    vm_queue q;
    vm_pout_init(&po);
    vm_queue_init(&q);
    /* normal release: note-off once, then bend center */
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);          /* 1 */
    CHECK(drain_msgs(&q) == 2);                                  /* 2 bend + note-on */
    CHECK(vm_pout_preview_stop(&po, &q) == 1);                   /* 3 */
    CHECK(expect_msg(&q, 0x80, 69, 0));                          /* 4 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 5 */
    CHECK(queue_empty(&q));                                      /* 6 */
    CHECK(!vm_pout_active(&po));                                 /* 7 */
    /* a stale/duplicate stop emits nothing (exactly once) */
    CHECK(vm_pout_preview_stop(&po, &q) == 0);                   /* 8 */
    CHECK(queue_empty(&q));                                      /* 9 */
    /* a fresh start after the release emits the full sequence again */
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);          /* 10 */
    CHECK(drain_msgs(&q) == 2);                                  /* 11 */
    /* the take-over/panic ending is the same single note-off + center:
     * the incoming key's own note is NEVER echoed (no 0x90 at all) */
    CHECK(vm_pout_preview_stop(&po, &q) == 1);                   /* 12 */
    CHECK(expect_msg(&q, 0x80, 69, 0));                          /* 13 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 14 */
    CHECK(queue_empty(&q));                                      /* 15 */
    /* disable/reset semantics: nothing can be outstanding afterwards */
    CHECK(vm_pout_preview_start(&po, &q, 880.0f) == 1);          /* 16 */
    CHECK(drain_msgs(&q) == 2);                                  /* 17 */
    CHECK(vm_pout_active(&po));                                  /* 18 */
    vm_pout_reset(&po);
    CHECK(!vm_pout_active(&po));                                 /* 19 */
    CHECK(vm_pout_preview_stop(&po, &q) == 0);                   /* 20 no stale off */
    CHECK(queue_empty(&q));                                      /* 21 */
    vm_pout_init(&po);                                           /* init == reset */
    CHECK(!vm_pout_active(&po));                                 /* 22 */
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);          /* 23 */
    CHECK(drain_msgs(&q) == 2);                                  /* 24 */
    vm_pout_reset(&po);
    CHECK(vm_pout_preview_stop(&po, &q) == 0);                   /* 25 */
    CHECK(queue_empty(&q));                                      /* 26 */
}

/* ------------------------------------------- preview echo suppression --- */

/* the echo-suppression gate (vm_pout_echo_suppress): while an emitted
 * preview note is outstanding, ONLY its own channel-1 note-on/off at that
 * note number is suppressed (velocity is not part of the decision: a DAW's
 * vel-0 note-on rides the same 0x90 kind); every other channel, note and
 * message class passes; a repeated start re-arms at the NEW note; the
 * exactly-once ending self-disarms so recorded playback (nothing
 * outstanding) is never gated */
static void scenario_pout_echo_gate(void)
{
    vm_pout po;
    vm_queue q;
    vm_pout_init(&po);
    vm_queue_init(&q);

    /* nothing outstanding: nothing of ours can come back — nothing gated */
    CHECK(!vm_pout_echo_suppress(&po, 0x90, 69));                /* 1  */
    CHECK(!vm_pout_echo_suppress(&po, 0x80, 69));                /* 2  */

    /* an emitted preview note (A4) arms the gate */
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);          /* 3  */
    CHECK(vm_pout_active(&po) && po.note == 69);                 /* 4  */
    (void)drain_msgs(&q);

    /* the exact echo shapes are suppressed */
    CHECK(vm_pout_echo_suppress(&po, 0x90, 69));                 /* 5  note-on (vel is not seen: vel 0 rides this too) */
    CHECK(vm_pout_echo_suppress(&po, 0x80, 69));                 /* 6  the cleanup's note-off */

    /* everything else passes untouched while the gate is armed */
    CHECK(!vm_pout_echo_suppress(&po, 0x90, 70));                /* 7  other note, channel 1, on  */
    CHECK(!vm_pout_echo_suppress(&po, 0x80, 70));                /* 8  other note, channel 1, off */
    CHECK(!vm_pout_echo_suppress(&po, 0x91, 69));                /* 9  same note, channel 2, on   */
    CHECK(!vm_pout_echo_suppress(&po, 0x81, 69));                /* 10 same note, channel 2, off  */
    CHECK(!vm_pout_echo_suppress(&po, 0xB0, 64));                /* 11 CC (sustain)               */
    CHECK(!vm_pout_echo_suppress(&po, 0xB0, 6));                 /* 12 CC (NRPN bookkeeping)      */
    CHECK(!vm_pout_echo_suppress(&po, 0xE0, 0));                 /* 13 pitch bend                 */

    /* a repeated preview start re-arms at the NEW note: the old note
     * passes again, the new note is gated */
    CHECK(vm_pout_preview_start(&po, &q, 880.0f) == 1);          /* 14 */
    CHECK(vm_pout_active(&po) && po.note == 81);                 /* 15 */
    CHECK(!vm_pout_echo_suppress(&po, 0x80, 69));                /* 16 old note passes */
    CHECK(vm_pout_echo_suppress(&po, 0x90, 81));                 /* 17 new note gated  */
    (void)drain_msgs(&q);

    /* the exactly-once ending self-disarms: the note-off/bend pair is
     * staged once, po->active clears, and the SAME note passes again —
     * recorded playback into the standalone is never gated */
    CHECK(vm_pout_preview_stop(&po, &q) == 1);                   /* 18 */
    CHECK(expect_msg(&q, 0x80, 81, 0));                          /* 19 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 20 */
    CHECK(queue_empty(&q));                                      /* 21 */
    CHECK(!vm_pout_active(&po));                                 /* 22 */
    CHECK(!vm_pout_echo_suppress(&po, 0x90, 81));                /* 23 disarmed: on passes  */
    CHECK(!vm_pout_echo_suppress(&po, 0x80, 81));                /* 24 disarmed: off passes */
    CHECK(!vm_pout_echo_suppress(&po, 0x90, 69));                /* 25 the old note too     */
}

/* the regression the gate exists for, at the note-machine layer the
 * standalone's apply() drives: with an emitted preview note outstanding,
 * the returned note-on/note-off pair leaves the note machine untouched (no
 * VM_EV_START take-over, no VM_EV_STOP) while genuine keys on other
 * channels/notes sound and stop normally, and the same note plays again
 * once the preview's note has ended (recorded playback) */
static void scenario_pout_echo_machine(void)
{
    vm_pout po;
    vm_notes nt;
    vm_queue q;
    vm_pout_init(&po);
    vm_notes_init(&nt);
    vm_queue_init(&q);

    /* the preview's emitted note (A4) is outstanding */
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);          /* 1  */
    CHECK(po.note == 69);                                        /* 2  */
    (void)drain_msgs(&q);

    /* a genuine key on the output's own channel (a different note) passes
     * the gate and starts the voice */
    CHECK(!vm_pout_echo_suppress(&po, 0x90, 62));                /* 3  */
    vm_notes_note_on(&nt, 0, 62, 100);
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 62)};
        CHECK(expect_events(&nt, w, 1));                         /* 4  */
    }

    /* the returned preview note-on is suppressed: no take-over START, no
     * key created, the genuine key untouched */
    CHECK(vm_pout_echo_suppress(&po, 0x90, 69));                 /* 5  */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                         /* 6  */
    }
    CHECK(top_is(&nt, 0, 62));                                   /* 7  */

    /* the returned preview note-off (the take-over cleanup's own echo
     * shape) is suppressed too: no VM_EV_STOP can fire from it */
    CHECK(vm_pout_echo_suppress(&po, 0x80, 69));                 /* 8  */
    {
        const vm_ev w[1] = {{VM_EV_NONE, 0, 0}};
        CHECK(expect_events(&nt, w, 0));                         /* 9  */
    }

    /* a genuine key of the SAME pitch on ANOTHER channel still passes */
    CHECK(!vm_pout_echo_suppress(&po, 0x91, 69));                /* 10 */
    vm_notes_note_on(&nt, 1, 69, 100);
    {
        const vm_ev w[] = {EV(VM_EV_LEGATO, 1, 69)};
        CHECK(expect_events(&nt, w, 1));                         /* 11 */
    }
    /* its note-off reveals the still-held channel-0 key (pitch-only) */
    CHECK(!vm_pout_echo_suppress(&po, 0x81, 69));                /* 12 */
    vm_notes_note_off(&nt, 1, 69);
    {
        const vm_ev w[] = {EV(VM_EV_PITCH, 0, 62)};
        CHECK(expect_events(&nt, w, 1));                         /* 13 */
    }

    /* the genuine channel-0 key ends: the voice stops normally */
    CHECK(!vm_pout_echo_suppress(&po, 0x80, 62));                /* 14 */
    vm_notes_note_off(&nt, 0, 62);
    {
        const vm_ev w[] = {EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 1));                         /* 15 */
    }

    /* the preview ends with its exactly-once cleanup, which disarms the
     * gate */
    CHECK(vm_pout_preview_stop(&po, &q) == 1);                   /* 16 */
    CHECK(expect_msg(&q, 0x80, 69, 0));                          /* 17 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                     /* 18 */
    CHECK(!vm_pout_active(&po));                                 /* 19 */

    /* recorded playback of the emitted note now reaches the machine and
     * starts the voice like any note-on (self-disarm proven end to end) */
    CHECK(!vm_pout_echo_suppress(&po, 0x90, 69));                /* 20 */
    vm_notes_note_on(&nt, 0, 69, 127);
    {
        const vm_ev w[] = {EV(VM_EV_START, 0, 69)};
        CHECK(expect_events(&nt, w, 1));                         /* 21 */
    }
    /* and its note-off stops it normally */
    CHECK(!vm_pout_echo_suppress(&po, 0x80, 69));                /* 22 */
    vm_notes_note_off(&nt, 0, 69);
    {
        const vm_ev w[] = {EV(VM_EV_STOP, 0, 0)};
        CHECK(expect_events(&nt, w, 1));                         /* 23 */
    }
}

/* ------------------------------------------------- pronunciation output --- */

/* one vm_pron_select emission, popped and compared against the exact
 * six-message protocol order (all channel 1): the plain transaction —
 * no placeholder — carrying the SHIFTED payload (canonical catalog
 * index + 1 — the unused value 0 is never emitted for a real phoneme) */
static void expect_pron_transaction(vm_queue *q, uint8_t index)
{
    CHECK(expect_msg(q, 0xB0, 99, 0));               /* NRPN MSB — parameter 0 */
    CHECK(expect_msg(q, 0xB0, 98, 0));               /* NRPN LSB — selection 0/0 */
    CHECK(expect_msg(q, 0xB0, 6, 127));              /* dictionary: IPA (127) */
    CHECK(expect_msg(q, 0xB0, 38, (uint8_t)(index + 1))); /* the SHIFTED payload applies */
    CHECK(expect_msg(q, 0xB0, 101, 127));            /* RPN Null MSB */
    CHECK(expect_msg(q, 0xB0, 100, 127));            /* RPN Null LSB */
}

/* the canonical IPA dictionary-127 NRPN exchange a UI selection emits: the
 * plain six-message transaction (no placeholder), exact order and channel,
 * the catalog boundary indices under the shift (index 0 -> payload 1, top
 * row 98 -> payload 99), the SAME index re-emitted on an explicit
 * re-selection (AU uiSelectPhoneme parity), and indices outside the actual
 * 1..99 payload range staging nothing at all */
static void scenario_pron_select(void)
{
    vm_queue q;
    vm_queue_init(&q);
    /* the six-message exchange for a mid-catalog index, in protocol order */
    vm_pron_select(&q, 42);
    expect_pron_transaction(&q, 42);                       /* 1..6 */
    CHECK(queue_empty(&q));                                /* 7 nothing else */
    /* the canonical catalog's boundaries under the shift: index 0 emits
     * payload 1 (the unused value 0 never names a phoneme) and the top row
     * 98 emits payload 99 */
    vm_pron_select(&q, 0);
    expect_pron_transaction(&q, 0);                        /* 8..13 payload 1 */
    vm_pron_select(&q, 98);
    expect_pron_transaction(&q, 98);                       /* 14..19 payload 99 */
    CHECK(queue_empty(&q));                                /* 20 */
    /* an explicit re-selection of the SAME index re-emits the full
     * exchange once each (no output dedup: a recorded stream must
     * re-select the phoneme to reproduce it) */
    vm_pron_select(&q, 42);
    expect_pron_transaction(&q, 42);                       /* 21..26 */
    vm_pron_select(&q, 42);
    expect_pron_transaction(&q, 42);                       /* 27..32 */
    CHECK(queue_empty(&q));                                /* 33 */
    /* outside the actual 1..99 payload range once shifted (payload
     * index+1 above 99): nothing at all — never a partial or dead
     * transaction a receiver could not resolve */
    vm_pron_select(&q, 99);
    vm_pron_select(&q, 126);
    vm_pron_select(&q, -1);
    vm_pron_select(&q, 127);
    vm_pron_select(&q, 128);
    vm_pron_select(&q, 100000);
    CHECK(queue_empty(&q));                                /* 34 */
}

/* the emitted exchange drives the pronunciation decoder exactly like the
 * AU's recorded stream: each six-message transaction completes ONE
 * transfer at the decoder — the real (IPA, index+1) — the trailing Null
 * deselecting afterwards, a re-recorded selection resolving again with
 * nothing armed beyond its own six messages, and the exchange surviving a
 * preview note's bend + note-on earlier on the same stream */
static void scenario_pron_roundtrip(void)
{
    vm_nrpn nr;
    vm_nrpn_init(&nr);
    vm_queue q;
    vm_queue_init(&q);
    vm_pout po;
    vm_pout_init(&po);
    vm_pronunciation p;
    vm_pronunciation caps[4];
    int ncaps;
    uint8_t s = 0, d1 = 0, d2 = 0;
    /* the exchange alone: one real transfer */
    vm_pron_select(&q, 42);
    ncaps = 0;
    while (vm_queue_pop(&q, &s, &d1, &d2) == 1)
        if (vm_nrpn_feed(&nr, s, d1, d2, &p))
            caps[ncaps++] = p;
    CHECK(ncaps == 1);                                     /* 1 */
    CHECK(expect_pron(&caps[0], DICT_IPA, 43));            /* 2 the shifted payload (42+1) */
    /* the trailing Null deselected the stream: a bare CC38 now does nothing */
    CHECK(feed_value(&nr, 0, 43, &p) == 0);                /* 3 */
    /* another recorded selection re-resolves with nothing armed beyond
     * its own six messages */
    vm_pron_select(&q, 7);
    ncaps = 0;
    while (vm_queue_pop(&q, &s, &d1, &d2) == 1)
        if (vm_nrpn_feed(&nr, s, d1, d2, &p))
            caps[ncaps++] = p;
    CHECK(ncaps == 1);                                     /* 4 */
    CHECK(expect_pron(&caps[0], DICT_IPA, 8));             /* 5 the shifted payload (7+1) */
    /* a preview note's bend + note-on earlier on the same stream (a
     * recorded preview followed by a selection) leaves the decoder
     * untouched: still exactly one real transfer */
    CHECK(vm_pout_preview_start(&po, &q, 440.0f) == 1);    /* 6 bend + note */
    vm_pron_select(&q, 98);
    ncaps = 0;
    while (vm_queue_pop(&q, &s, &d1, &d2) == 1)
        if (vm_nrpn_feed(&nr, s, d1, d2, &p))
            caps[ncaps++] = p;
    CHECK(ncaps == 1);                                     /* 7 */
    CHECK(expect_pron(&caps[0], DICT_IPA, 99));            /* 8 the top shifted payload */
    /* the trailing Null deselected again */
    CHECK(feed_value(&nr, 0, 0, &p) == 0);                 /* 9 */
}

/* ------------------------------------------------- preview-start snapshot --- */

/* the standalone's accepted-preview-start OUTPUT transaction in its phases
 * (the Zig binding's previewStart stages PHASE 1 (snapshot) and PHASE 2
 * (bend) as one flushed batch, requests the recording gap shim call when
 * the bend staged, and only then stages/flushes PHASE 3): PHASE 1 stages
 * the repeated-start cleanup plus the CURRENT phoneme's canonical IPA
 * dictionary-127 NRPN snapshot — the protocol's plain six-message
 * transaction (no placeholder) — and reports whether a snapshot went out;
 * PHASE 2 stages the 14-bit bend (WITHOUT the note-on and with NO RPN
 * setup — receivers keep their own standard ±2 range) and fills the
 * quantized note; PHASE 3 stages the note-on alone, after its bend — a
 * recording is self-contained even when the phoneme was selected before
 * record-arm, and the DAW keeps bend-before-note-on. Pinned here: the
 * exact staged order per phase, the phase returns that drive the gap and
 * note decisions (phase 1: 1 with a valid index, 0 — no NRPN at all — for
 * unresolvable/out-of-range indices; phase 2: 0 for an unrepresentable
 * pitch — no gap, no note-on), the output note becoming outstanding only
 * at the phase-3 note-on, and the recorded A->B stream resolving IN ORDER
 * through the real decoder (each transaction completes exactly one real
 * shifted transfer; the initial A applies before the later B). The gap
 * request itself is shim-level (vm_recording_gap) and is asserted by the
 * integration test's recorder. */
static void scenario_pout_start_phoneme(void)
{
    vm_pout po;
    vm_queue q;
    vm_pout_init(&po);
    vm_queue_init(&q);
    uint8_t note = 0;
    /* PHASE 1, fresh start, valid index: no cleanup outstanding, the
     * snapshot staged (the plain six-message transaction), 1 = staged */
    CHECK(vm_pout_preview_stage_phoneme(&po, &q, 42) == 1); /* 1 */
    expect_pron_transaction(&q, 42);                        /* 2..7 the snapshot */
    CHECK(queue_empty(&q));                                 /* 8 nothing else yet */
    /* PHASE 2 at 440: the bend staged, the note filled, but the output
     * note is NOT yet outstanding — it arms only at the phase-3 note-on */
    CHECK(vm_pout_preview_stage_pitch(&po, &q, 440.0f, &note) == 1); /* 9 */
    CHECK(note == 69);                                      /* 10 */
    CHECK(!vm_pout_active(&po));                            /* 11 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                /* 12 bend 8192 (no RPN setup) */
    CHECK(queue_empty(&q));                                 /* 13 no note-on yet */
    /* PHASE 3: the note-on alone, AFTER its bend */
    vm_pout_preview_stage_note(&po, &q, note);
    CHECK(expect_msg(&q, 0x90, 69, 127));                   /* 14 */
    CHECK(queue_empty(&q));                                 /* 15 */
    CHECK(vm_pout_active(&po));                             /* 16 armed at the note-on */
    /* a repeated start, PHASE 1: the old note's cleanup AND the new
     * snapshot stage as one immediately flushed batch */
    CHECK(vm_pout_preview_stage_phoneme(&po, &q, 7) == 1);  /* 17 */
    CHECK(expect_msg(&q, 0x80, 69, 0));                     /* 18 old note off */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                /* 19 bend center */
    expect_pron_transaction(&q, 7);                         /* 20..25 the new snapshot */
    CHECK(queue_empty(&q));                                 /* 26 */
    /* PHASE 2 at 880, then PHASE 3 */
    CHECK(vm_pout_preview_stage_pitch(&po, &q, 880.0f, &note) == 1); /* 27 */
    CHECK(note == 81);                                      /* 28 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                /* 29 */
    CHECK(queue_empty(&q));                                 /* 30 */
    vm_pout_preview_stage_note(&po, &q, note);
    CHECK(expect_msg(&q, 0x90, 81, 127));                   /* 31 */
    CHECK(queue_empty(&q));                                 /* 32 */
    /* an unrepresentable PHASE 2: the snapshot stays out (selection state,
     * not a note) but no bend, no gap and no note-on follow */
    CHECK(vm_pout_preview_stage_phoneme(&po, &q, 42) == 1); /* 33 */
    CHECK(expect_msg(&q, 0x80, 81, 0));                     /* 34 exactly-once off */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                /* 35 center */
    expect_pron_transaction(&q, 42);                        /* 36..41 the snapshot stayed */
    CHECK(vm_pout_preview_stage_pitch(&po, &q, 7.0f, &note) == 0); /* 42 */
    CHECK(queue_empty(&q));                                 /* 43 nothing followed */
    CHECK(!vm_pout_active(&po));                            /* 44 */
    /* an unresolvable index (-1), nothing outstanding: PHASE 1 stages
     * NOTHING and returns 0 — no NRPN at all; the pitch phases still run */
    CHECK(vm_pout_preview_stage_phoneme(&po, &q, -1) == 0); /* 45 */
    CHECK(queue_empty(&q));                                 /* 46 */
    CHECK(vm_pout_preview_stage_pitch(&po, &q, 440.0f, &note) == 1); /* 47 */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                /* 48 */
    CHECK(queue_empty(&q));                                 /* 49 */
    vm_pout_preview_stage_note(&po, &q, note);
    CHECK(expect_msg(&q, 0x90, 69, 127));                   /* 50 */
    CHECK(queue_empty(&q));                                 /* 51 */
    /* an index beyond the actual 1..99 payload range (99: its shifted
     * payload 100 a receiver would never resolve), repeated start: no
     * snapshot — but the cleanup still stages alone, and the pitch phases
     * follow it */
    CHECK(vm_pout_preview_stage_phoneme(&po, &q, 99) == 0); /* 52 */
    CHECK(expect_msg(&q, 0x80, 69, 0));                     /* 53 cleanup alone */
    CHECK(expect_msg(&q, 0xE0, 0x00, 0x40));                /* 54 */
    CHECK(queue_empty(&q));                                 /* 55 no snapshot */
    CHECK(vm_pout_preview_stage_pitch(&po, &q, 880.0f, &note) == 1); /* 56 */
    vm_pout_preview_stage_note(&po, &q, note);
    CHECK(drain_msgs(&q) == 2);                             /* 57 bend + on, no NRPN */
    /* the recorded A->B stream (the initial snapshot for a phoneme picked
     * before record-arm, a later start re-selecting B) resolves IN ORDER
     * through the real decoder: exactly two transfers — A's shifted
     * payload, then B's — A applied before B */
    vm_pout_init(&po);
    vm_queue_init(&q);
    vm_nrpn nr;
    vm_nrpn_init(&nr);
    vm_pronunciation p;
    vm_pronunciation caps[2];
    int ncaps = 0;
    uint8_t s = 0, d1 = 0, d2 = 0;
    CHECK(vm_pout_preview_stage_phoneme(&po, &q, 42) == 1); /* 58 A */
    CHECK(vm_pout_preview_stage_pitch(&po, &q, 440.0f, &note) == 1); /* 59 */
    vm_pout_preview_stage_note(&po, &q, note);
    CHECK(vm_pout_preview_stage_phoneme(&po, &q, 7) == 1);  /* 60 B */
    CHECK(vm_pout_preview_stage_pitch(&po, &q, 880.0f, &note) == 1); /* 61 */
    vm_pout_preview_stage_note(&po, &q, note);
    while (vm_queue_pop(&q, &s, &d1, &d2) == 1)
        if (vm_nrpn_feed(&nr, s, d1, d2, &p))
            caps[ncaps++] = p;
    CHECK(ncaps == 2);                                      /* 62 one real transfer per transaction */
    CHECK(expect_pron(&caps[0], DICT_IPA, 43));             /* 63 A applied before B (42+1) */
    CHECK(expect_pron(&caps[1], DICT_IPA, 8));              /* 64 (7+1) */
}

/* ------------------------------------------------- params vs pronunciation --- */

/* incoming mapped parameter CCs are unrelated CCs to the pronunciation
 * decoder (the armed dictionary survives untouched), and the OUTPUT path
 * never touches the decoder either; the RPN Null still deselects after
 * mapped-CC traffic */
static void scenario_param_nrpn_coexist(void)
{
    vm_nrpn nr;
    vm_nrpn_init(&nr);
    vm_queue out;
    vm_queue_init(&out);
    vm_pronunciation p;
    select_nrpn(&nr, 0);
    (void)feed_cc(&nr, 0, 6, DICT_IPA);                          /* dictionary armed */
    /* mapped parameter CCs on any channel: reported by nothing, decoder
     * state untouched */
    CHECK(feed_cc(&nr, 0, 20, 100) == 0);                        /* 1 */
    CHECK(feed_cc(&nr, 0, 31, 0) == 0);                          /* 2 */
    CHECK(feed_cc(&nr, 1, 102, 64) == 0);                        /* 3 */
    CHECK(feed_cc(&nr, 1, 118, 127) == 0);                       /* 4 */
    CHECK(feed_value(&nr, 0, 42, &p) == 1
          && expect_pron(&p, DICT_IPA, 42));                     /* 5 transfer intact */
    /* the output path stages CCs only: no decoder feedback exists */
    vm_param_emit(&out, 3, 90);
    vm_param_emit(&out, 12, 10);
    CHECK(expect_msg(&out, 0xB0, 23, 90));                       /* 6 pressure CC23 */
    CHECK(expect_msg(&out, 0xB0, 102, 10));                      /* 7 jaw CC102 */
    CHECK(queue_empty(&out));                                    /* 8 nothing else */
    CHECK(feed_value(&nr, 0, 43, &p) == 1
          && expect_pron(&p, DICT_IPA, 43));                     /* 9 still armed */
    /* the RPN Null pair still deselects after mapped-CC traffic */
    CHECK(feed_cc(&nr, 0, 101, 127) == 0);                       /* 10 */
    CHECK(feed_cc(&nr, 0, 100, 127) == 0);                       /* 11 */
    CHECK(send_dict(&nr, 0, DICT_IPA, 7, &p) == 0);              /* 12 deselected */
}

/* ---------------------------------------------------------------- the list --- */

static const struct {
    const char *name;
    int expected;
    void (*fn)(void);
} SCENARIOS[] = {
    {"nrpn_apply", 22, scenario_nrpn_apply},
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
    {"param_map", 29, scenario_param_map},
    {"param_convert", 29, scenario_param_convert},
    {"pout_start", 39, scenario_pout_start},
    {"pout_start_phoneme", 64, scenario_pout_start_phoneme},
    {"pout_live", 40, scenario_pout_live},
    {"pout_cleanup", 26, scenario_pout_cleanup},
    {"pout_echo_gate", 25, scenario_pout_echo_gate},
    {"pout_echo_machine", 23, scenario_pout_echo_machine},
    {"pron_select", 34, scenario_pron_select},
    {"pron_roundtrip", 9, scenario_pron_roundtrip},
    {"param_nrpn_coexist", 12, scenario_param_nrpn_coexist},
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
