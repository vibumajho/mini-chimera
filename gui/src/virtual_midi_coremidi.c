/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * CoreMIDI shim for the standalone virtual-MIDI destination and source
 * (see virtual_midi.h for the contracts). Compiles on every target: the
 * __APPLE__ branch is the real client/destination/source lifecycle; every
 * other target gets stubs where vm_enable always fails, so "off" means no
 * MIDI client/endpoint exists.
 *
 * Thread model (binding): vm_enable/vm_disable/vm_send run on the GUI main
 * thread; the read proc runs on CoreMIDI's own thread and only feeds packet
 * bytes into the parser and the preallocated queue — never the engine,
 * never an allocation, never UI/audio work. Output only ever originates on
 * the main thread (UI-accepted parameter changes and preview notes are
 * staged there) and leaves through MIDIReceived on the virtual source, one
 * complete MIDI1 3-byte packet per vm_send.
 *
 * Stream state lives in ONE static vm_parser per process (one destination and
 * one source per process, so instances stay independent) and therefore
 * survives packet AND read-callback boundaries: legacy CoreMIDI may split a
 * message, running status or a sysex across packets. vm_enable/vm_disable
 * reset it together with the queue.
 */

#include "virtual_midi.h"

#if defined(__APPLE__)

#include <CoreMIDI/CoreMIDI.h>

#include <mach/mach_time.h>
#include <stdio.h>
#include <unistd.h>

static MIDIClientRef g_client = 0;
static MIDIEndpointRef g_dest = 0;
static MIDIEndpointRef g_source = 0;
static char g_endpoint_name[64];
static char g_source_name[64];
static vm_parser g_parser;
static int g_enabled = 0;

/* The recording gap's floor (see vm_recording_gap): packets sent before
 * real time passes this host timestamp are stamped AT it, so a DAW
 * recording the source sees the gap without the send order or the main
 * thread ever waiting. 0 = no pending floor. */
static uint64_t g_gap_floor = 0;
static mach_timebase_info_data_t g_timebase;
static int g_timebase_ok = 0;

static uint64_t gap_host_ticks(uint32_t microseconds)
{
    if (g_timebase_ok == 0) {
        (void)mach_timebase_info(&g_timebase);
        g_timebase_ok = 1;
    }
    /* microseconds -> nanoseconds -> host ticks (denom/numer ns per tick);
     * uint64 arithmetic: 2000 us is ~2e6 ns, far from any overflow */
    const uint64_t ns = (uint64_t)microseconds * 1000u;
    return ns * (uint64_t)g_timebase.denom / (uint64_t)g_timebase.numer;
}

static void MIDIReadProc_vm(const MIDIPacketList *list, void *readProcRefCon,
                            void *srcConnRefCon)
{
    (void)readProcRefCon;
    (void)srcConnRefCon;
    if (list == NULL || list->numPackets == 0)
        return;
    vm_queue *q = vm_queue_shared();
    const MIDIPacket *pkt = &list->packet[0];
    for (UInt32 p = 0; p < list->numPackets; p++) {
        UInt16 len = pkt->length;
        if (len > 256)
            len = 256; /* MIDIPacket data is a fixed 256-byte array */
        vm_parser_bytes(&g_parser, q, pkt->data, (unsigned)len);
        pkt = MIDIPacketNext(pkt);
    }
}

int vm_enable(void)
{
    if (g_enabled != 0)
        return 1;
    if (g_dest != 0 || g_source != 0 || g_client != 0)
        vm_disable(); /* defensive: clean any half-created state first */
    vm_queue_init(vm_queue_shared());
    vm_parser_init(&g_parser); /* a fresh enable starts a fresh byte stream */

    char client_name[64];
    (void)snprintf(client_name, sizeof client_name, "mini-chimera-standalone-%d",
                   (int)getpid());
    (void)snprintf(g_endpoint_name, sizeof g_endpoint_name, "mini-chimera standalone %d",
                   (int)getpid());
    (void)snprintf(g_source_name, sizeof g_source_name, "mini-chimera standalone %d Output",
                   (int)getpid());

    CFStringRef client_cf =
        CFStringCreateWithCString(kCFAllocatorDefault, client_name, kCFStringEncodingUTF8);
    if (client_cf == NULL)
        return 0;
    const OSStatus client_err = MIDIClientCreate(client_cf, NULL, NULL, &g_client);
    CFRelease(client_cf);
    if (client_err != noErr || g_client == 0) {
        g_client = 0;
        return 0;
    }

    CFStringRef endpoint_cf =
        CFStringCreateWithCString(kCFAllocatorDefault, g_endpoint_name, kCFStringEncodingUTF8);
    if (endpoint_cf == NULL) {
        MIDIClientDispose(g_client);
        g_client = 0;
        return 0;
    }
    const OSStatus dest_err =
        MIDIDestinationCreate(g_client, endpoint_cf, MIDIReadProc_vm, NULL, &g_dest);
    CFRelease(endpoint_cf);
    if (dest_err != noErr || g_dest == 0) {
        g_dest = 0;
        MIDIClientDispose(g_client);
        g_client = 0;
        return 0;
    }

    /* the virtual SOURCE on the same client: what the app sends (parameter
     * CCs, preview notes) reaches a DAW through MIDIReceived on it */
    CFStringRef source_cf =
        CFStringCreateWithCString(kCFAllocatorDefault, g_source_name, kCFStringEncodingUTF8);
    if (source_cf == NULL) {
        MIDIEndpointDispose(g_dest);
        g_dest = 0;
        MIDIClientDispose(g_client);
        g_client = 0;
        return 0;
    }
    const OSStatus source_err = MIDISourceCreate(g_client, source_cf, &g_source);
    CFRelease(source_cf);
    if (source_err != noErr || g_source == 0) {
        g_source = 0;
        MIDIEndpointDispose(g_dest);
        g_dest = 0;
        MIDIClientDispose(g_client);
        g_client = 0;
        return 0;
    }

    g_enabled = 1;
    return 1;
}

void vm_disable(void)
{
    g_enabled = 0;
    g_gap_floor = 0; /* a pending floor cannot outlive the source */
    if (g_dest != 0) {
        MIDIEndpointDispose(g_dest);
        g_dest = 0;
    }
    if (g_source != 0) {
        MIDIEndpointDispose(g_source);
        g_source = 0;
    }
    if (g_client != 0) {
        /* disposing the client detaches its endpoints synchronously: no
         * read proc can race the queue/parser reset after this returns */
        MIDIClientDispose(g_client);
        g_client = 0;
    }
    vm_queue_reset(vm_queue_shared());
    vm_parser_init(&g_parser);
}

const char *vm_endpoint_name(void)
{
    return g_enabled != 0 ? g_endpoint_name : NULL;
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
    if (g_enabled == 0 || g_source == 0)
        return 0;
    /* one complete MIDI1 3-byte packet per send; timestamp 0 = now, except
     * while a recording gap floor is pending: every packet sent before
     * real time passes the floor carries the floor's timestamp, so a DAW
     * recording this source keeps the flushed pitch bend ahead of the
     * note-on that follows it. The SEND ORDER is untouched and nothing
     * blocks — the floor is a packet timestamp, not a sleep. */
    MIDITimeStamp ts = (MIDITimeStamp)0;
    if (g_gap_floor != 0) {
        const uint64_t now = mach_absolute_time();
        if (now < g_gap_floor) {
            ts = (MIDITimeStamp)g_gap_floor;
        } else {
            g_gap_floor = 0; /* the floor has passed: back to immediate */
        }
    }
    MIDIPacketList plist;
    MIDIPacket *pkt = MIDIPacketListInit(&plist);
    const Byte data[3] = { (Byte)status, (Byte)d1, (Byte)d2 };
    pkt = MIDIPacketListAdd(&plist, (ByteCount)sizeof plist, pkt, ts, 3, data);
    if (pkt == NULL)
        return 0;
    return MIDIReceived(g_source, &plist) == noErr ? 1 : 0;
}

void vm_recording_gap(uint32_t microseconds)
{
    if (g_enabled == 0 || microseconds == 0)
        return;
    /* a fresh request overwrites any pending floor; the floor self-expires
     * once real time passes it (see vm_send) */
    g_gap_floor = mach_absolute_time() + gap_host_ticks(microseconds);
}

#else /* !__APPLE__ — clean no-op stubs: virtual MIDI stays off */

int vm_enable(void)
{
    return 0;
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
    (void)status;
    (void)d1;
    (void)d2;
    return 0;
}

uint32_t vm_dropped(void)
{
    return 0;
}

int vm_send(uint8_t status, uint8_t d1, uint8_t d2)
{
    (void)status;
    (void)d1;
    (void)d2;
    return 0;
}

void vm_recording_gap(uint32_t microseconds)
{
    (void)microseconds;
}

#endif /* __APPLE__ */
