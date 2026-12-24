/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Test stand-in for the CoreMIDI shim (gui/src/virtual_midi_coremidi.c):
 * build.zig's test-vm-engine step links this INSTEAD of the real shim into
 * the VirtualMidi<->engine integration test (gui/src/vm_engine_test.zig).
 * The platform-free layers (virtual_midi.c) and the Zig binding stay real;
 * the CoreMIDI boundary becomes a bounded in-process recorder so the test
 * can assert exactly what the output planners sent through the virtual
 * source — with no CoreMIDI client, endpoint or framework linkage, on any
 * platform.
 *
 * vm_send records into a fixed log and reports success (the planners'
 * exactly-once state advances exactly as in the app); vm_recording_gap
 * records each gap REQUEST with the send-log length at the moment it was
 * requested (so tests can assert the one gap of a normal preview start —
 * between the flushed snapshot + bend batch and the note-on) without
 * touching the message log; vm_enable always fails (the test arms
 * VirtualMidi.enabled
 * directly and never toggles the shim); vm_pop/vm_dropped keep delegating
 * to the shared queue so incoming destination traffic takes the real
 * delivery path (vm_parser_bytes into vm_queue_shared, drained by
 * VirtualMidi.frame).
 */
#include "virtual_midi.h"

#include <string.h>

#define VM_TEST_SEND_CAP 256
#define VM_TEST_GAP_CAP 64

static struct {
    uint8_t status[VM_TEST_SEND_CAP];
    uint8_t d1[VM_TEST_SEND_CAP];
    uint8_t d2[VM_TEST_SEND_CAP];
    uint32_t count;
} g_send_log;

static struct {
    uint32_t pos[VM_TEST_GAP_CAP]; /* send-log length at each request */
    uint32_t count;
} g_gap_log;

int vm_enable(void)
{
    return 0; /* never enabled: the test arms the binding layer directly */
}

void vm_disable(void)
{
}

const char *vm_endpoint_name(void)
{
    return NULL;
}

int vm_pop(uint8_t *status, uint8_t *d1, uint8_t *d2)
{
    return vm_queue_pop(vm_queue_shared(), status, d1, d2);
}

uint32_t vm_dropped(void)
{
    return vm_queue_dropped(vm_queue_shared());
}

int vm_send(uint8_t status, uint8_t d1, uint8_t d2)
{
    if (g_send_log.count < VM_TEST_SEND_CAP) {
        g_send_log.status[g_send_log.count] = status;
        g_send_log.d1[g_send_log.count] = d1;
        g_send_log.d2[g_send_log.count] = d2;
        g_send_log.count++;
    }
    return 1;
}

void vm_recording_gap(uint32_t microseconds)
{
    (void)microseconds; /* the request itself is what the test observes;
                         * the real shim turns it into packet timestamps */
    if (g_gap_log.count < VM_TEST_GAP_CAP) {
        g_gap_log.pos[g_gap_log.count] = g_send_log.count;
        g_gap_log.count++;
    }
}

/* ---- the recorder's inspection API (vm_engine_test.zig) ---- */

void vm_test_send_clear(void)
{
    memset(&g_send_log, 0, sizeof g_send_log);
    memset(&g_gap_log, 0, sizeof g_gap_log);
}

uint32_t vm_test_send_count(void)
{
    return g_send_log.count;
}

/* fills the out pointers from log slot i; 0 when i is past the end */
int vm_test_send_get(uint32_t i, uint8_t *status, uint8_t *d1, uint8_t *d2)
{
    if (i >= g_send_log.count)
        return 0;
    *status = g_send_log.status[i];
    *d1 = g_send_log.d1[i];
    *d2 = g_send_log.d2[i];
    return 1;
}

uint32_t vm_test_gap_count(void)
{
    return g_gap_log.count;
}

/* fills *pos with the send-log length at the n-th gap request; 0 when n is
 * past the end */
int vm_test_gap_at(uint32_t n, uint32_t *pos)
{
    if (n >= g_gap_log.count)
        return 0;
    *pos = g_gap_log.pos[n];
    return 1;
}
