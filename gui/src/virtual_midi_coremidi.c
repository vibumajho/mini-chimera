/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * CoreMIDI shim for the standalone virtual-MIDI destination
 * (see virtual_midi.h for the contracts). Compiles on every target: the
 * __APPLE__ branch is the real client/destination lifecycle; every other
 * target gets stubs where vm_enable always fails, so "off" means no MIDI
 * client/destination exists.
 *
 * Thread model (binding): vm_enable/vm_disable run on the GUI main thread;
 * the read proc runs on CoreMIDI's own thread and only feeds packet bytes
 * into the parser and the preallocated queue — never the engine, never an
 * allocation, never UI/audio work.
 *
 * Stream state lives in ONE static vm_parser per process (one destination per
 * process, so instances stay independent) and therefore survives packet AND
 * read-callback boundaries: legacy CoreMIDI may split a message, running
 * status or a sysex across packets. vm_enable/vm_disable reset it together
 * with the queue.
 */

#include "virtual_midi.h"

#if defined(__APPLE__)

#include <CoreMIDI/CoreMIDI.h>

#include <stdio.h>
#include <unistd.h>

static MIDIClientRef g_client = 0;
static MIDIEndpointRef g_dest = 0;
static char g_endpoint_name[64];
static vm_parser g_parser;
static int g_enabled = 0;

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
    if (g_dest != 0 || g_client != 0)
        vm_disable(); /* defensive: clean any half-created state first */
    vm_queue_init(vm_queue_shared());
    vm_parser_init(&g_parser); /* a fresh enable starts a fresh byte stream */

    char client_name[64];
    (void)snprintf(client_name, sizeof client_name, "mini-chimera-standalone-%d",
                   (int)getpid());
    (void)snprintf(g_endpoint_name, sizeof g_endpoint_name, "mini-chimera standalone %d",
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

    g_enabled = 1;
    return 1;
}

void vm_disable(void)
{
    g_enabled = 0;
    if (g_dest != 0) {
        MIDIEndpointDispose(g_dest);
        g_dest = 0;
    }
    if (g_client != 0) {
        /* disposing the client detaches its sources synchronously: no read
         * proc can race the queue/parser reset after this returns */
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

#endif /* __APPLE__ */
