/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * ChimeraBridge implementation; the contracts live in include/ChimeraBridge.h.
 *
 * Memory ordering, stated once and referred to below:
 *
 * - Queue: one os_unfair_lock guards the whole ring (head, tail, slots). Every
 *   queue-state access happens while holding it, and a lock handover creates a
 *   C11 "synchronizes-with" edge (acquire on lock, release on unlock), so
 *   head/tail/slots are plain non-atomic memory with no data race. The realtime
 *   side never *waits* for that lock: os_unfair_lock_trylock is a single atomic
 *   read-modify-write that either takes the lock or fails immediately — no
 *   blocking, no waiter queues, no priority donation, hence usable on a render
 *   thread. Producers use the ordinary blocking lock: waiting briefly is fine
 *   off the audio thread, and critical sections are a bounded struct copy.
 *   A trylock may also fail transiently while the lock is being handed over
 *   (unfair locks make no fairness promises); that is by design — a missed pop
 *   is one render cycle late, never late-blocked.
 *
 * - The dropped counter is the only lock-free queue datum: incremented under
 *   the lock, read without it. memory_order_relaxed suffices both ways — a
 *   statistics counter orders nothing else, is monotonic, and a slightly stale
 *   read is harmless. (It must still be atomic: a plain read would race with a
 *   concurrent increment and be UB.)
 *
 * - Mirror: each slot is one aligned 32-bit atomic word. Atomicity alone makes
 *   a load/store of the word indivisible (never a torn float); relaxed ordering
 *   suffices because every slot is a self-contained snapshot — no other memory
 *   must be made visible along with it, so nothing needs acquire/release edges.
 *   On arm64/x86_64 these compile to single ordinary load/store instructions.
 *
 * - Snapshot (two-slot seqlock, single writer / single reader): each slot
 *   carries its own sequence, odd while the writer is writing it and even when
 *   stable (+2 per publication of that slot); a separate atomic index names the
 *   currently published slot. Writer: mark the inactive slot odd (relaxed
 *   store), then a release FENCE so the frame bytes can never become visible
 *   before the "being written" mark; write the bytes; store the sequence even
 *   with release (publishes the bytes); flip `published` with release (orders
 *   the slot completion before the flip). Reader: acquire-load `published`,
 *   acquire-load that slot's sequence (even), copy, then an acquire FENCE —
 *   load-load pinning: without it a weak CPU may delay the copy's plain loads
 *   past the sequence re-read, accepting a torn frame while the sequence still
 *   reads old — then re-acquire both; if
 *   the sequence changed or the index moved — the writer wrapped onto the
 *   reader's slot mid-copy — the copy is discarded and retried (bounded), so a
 *   torn frame is never returned. The copy itself does race with a concurrent
 *   rewrite by design; detecting and discarding that race is exactly what the
 *   seqlock does, and with the barrier pairs shown it is the standard practice
 *   on arm64/x86_64 (x86 TSO orders the writer's stores; arm64 gets stlr/ldar
 *   and dmb from the release/acquire ops and fence).
 */
#include "ChimeraBridge.h"

#include <os/lock.h>
#include <stdatomic.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>

/* The mirror's contract is a verbatim IEEE-754 binary32 bit pipe. */
_Static_assert(sizeof(float) == sizeof(uint32_t), "ChimeraBridgeMirror needs 32-bit IEEE-754 floats");
_Static_assert(sizeof(ChimeraBridgeCommand) == 24, "unexpected padding in ChimeraBridgeCommand");

/* float <-> uint32 without going through arithmetic (which may canonicalise
 * NaNs or fold -0.0): memcpy per the C standard's strict-aliasing escape hatch. */
static uint32_t float_bits(float f)
{
    uint32_t u;
    memcpy(&u, &f, sizeof u);
    return u;
}

static float bits_float(uint32_t u)
{
    float f;
    memcpy(&f, &u, sizeof f);
    return f;
}

/* ------------------------------------------------------------------ queue --- */

struct ChimeraBridgeQueue {
    /* One lock shared by every producer push and the consumer try-pop ("all
     * producers share the producer lock"). Shared heap memory, as
     * os_unfair_lock requires: it lives inside the context, never on a stack. */
    os_unfair_lock lock;
    /* Whole-command indices, not slot indices: both grow without bound and the
     * ring slot is index % capacity. head == tail means empty, tail - head ==
     * capacity means full, FIFO order falls out of the arithmetic, and 64 bits
     * do not wrap in any realistic session. Valid only under `lock`. */
    uint64_t head; /* next command to pop */
    uint64_t tail; /* next slot to fill */
    uint32_t capacity;
    atomic_uint_least32_t dropped; /* lock-free; see the ordering note above */
    /* capacity preallocated command slots: one allocation together with the
     * context (flexible array), nothing allocated after create. */
    ChimeraBridgeCommand slots[];
};

ChimeraBridgeQueue *chimera_bridge_queue_create(uint32_t capacity)
{
    ChimeraBridgeQueue *q;
    /* Local, documented-form initialization, then copy the still-unheld initial
     * state into the heap context (a lock's identity is its address; copying
     * the initial value before first use is fine). */
    os_unfair_lock lock = OS_UNFAIR_LOCK_INIT;
    size_t bytes;

    if (capacity == 0 || capacity > CHIMERA_BRIDGE_QUEUE_CAPACITY_MAX)
        return NULL;
    bytes = sizeof(ChimeraBridgeQueue) + (size_t)capacity * sizeof q->slots[0];
    q = malloc(bytes);
    if (q == NULL)
        return NULL;
    q->lock = lock;
    q->head = 0;
    q->tail = 0;
    q->capacity = capacity;
    /* malloc'd bytes are not a valid atomic value yet: initialize it. */
    atomic_init(&q->dropped, 0);
    /* slots[] stay uninitialized: every slot is written by a push under the
     * lock before any pop can read it. */
    return q;
}

void chimera_bridge_queue_destroy(ChimeraBridgeQueue *q)
{
    free(q);
}

int chimera_bridge_queue_push(ChimeraBridgeQueue *q, const ChimeraBridgeCommand *command)
{
    uint64_t slot;

    if (q == NULL || command == NULL)
        return CHIMERA_BRIDGE_ERR_INVALID;
    /* Producer side: may briefly wait (non-RT context). The lock acquire orders
     * our slot write against every other producer's and the consumer's. */
    os_unfair_lock_lock(&q->lock);
    if (q->tail - q->head >= q->capacity) {
        /* Full: refuse and count. Relaxed increment (ordering note in the file
         * header); the counter read is atomic even though we hold the lock,
         * because readers do not. */
        atomic_fetch_add_explicit(&q->dropped, 1, memory_order_relaxed);
        os_unfair_lock_unlock(&q->lock);
        return CHIMERA_BRIDGE_ERR_FULL;
    }
    slot = q->tail % q->capacity;
    q->slots[slot] = *command;
    q->tail++;
    /* Release store of the lock publishes the slot write to whoever acquires
     * next (producer or try-popping consumer). */
    os_unfair_lock_unlock(&q->lock);
    return CHIMERA_BRIDGE_OK;
}

int chimera_bridge_queue_try_pop(ChimeraBridgeQueue *q, ChimeraBridgeCommand *out)
{
    int popped = 0;

    if (q == NULL || out == NULL)
        return CHIMERA_BRIDGE_ERR_INVALID;
    /* Real-time discipline: never wait on the render thread. If any producer
     * holds the lock right now, report "no command" — the consumer retries on
     * its next render cycle and finds the command then. */
    if (!os_unfair_lock_trylock(&q->lock))
        return 0;
    if (q->head != q->tail) {
        *out = q->slots[q->head % q->capacity];
        q->head++;
        popped = 1;
    }
    os_unfair_lock_unlock(&q->lock);
    return popped;
}

uint32_t chimera_bridge_queue_dropped(const ChimeraBridgeQueue *q)
{
    if (q == NULL)
        return 0;
    return (uint32_t)atomic_load_explicit(&q->dropped, memory_order_relaxed);
}

uint32_t chimera_bridge_queue_capacity(const ChimeraBridgeQueue *q)
{
    return q == NULL ? 0 : q->capacity;
}

/* ----------------------------------------------------------------- mirror --- */

struct ChimeraBridgeMirror {
    uint32_t slot_count;
    /* Selection words: two independent relaxed atomics (contract in the header:
     * consistent pairs are the reader's re-read-generation job). */
    atomic_uint_least32_t phoneme;
    atomic_uint_least32_t generation;
    /* slot_count preallocated float mirrors, one allocation with the context. */
    atomic_uint_least32_t slots[];
};

ChimeraBridgeMirror *chimera_bridge_mirror_create(uint32_t slot_count)
{
    ChimeraBridgeMirror *m;
    uint32_t i;

    if (slot_count == 0 || slot_count > CHIMERA_BRIDGE_MIRROR_SLOTS_MAX)
        return NULL;
    m = malloc(sizeof(ChimeraBridgeMirror) + (size_t)slot_count * sizeof m->slots[0]);
    if (m == NULL)
        return NULL;
    m->slot_count = slot_count;
    atomic_init(&m->phoneme, 0);
    atomic_init(&m->generation, 0);
    /* Every slot starts as positive zero (bit pattern 0) so an untouched slot
     * reads 0.0f, as the header promises. */
    for (i = 0; i < slot_count; i++)
        atomic_init(&m->slots[i], 0);
    return m;
}

void chimera_bridge_mirror_destroy(ChimeraBridgeMirror *m)
{
    free(m);
}

uint32_t chimera_bridge_mirror_slot_count(const ChimeraBridgeMirror *m)
{
    return m == NULL ? 0 : m->slot_count;
}

int chimera_bridge_mirror_set(ChimeraBridgeMirror *m, uint32_t slot, float value)
{
    if (m == NULL || slot >= m->slot_count)
        return CHIMERA_BRIDGE_ERR_INVALID;
    /* Relaxed store: the 32-bit snapshot is self-contained (ordering note in
     * the file header). Atomicity guarantees the slot is never half-written. */
    atomic_store_explicit(&m->slots[slot], float_bits(value), memory_order_relaxed);
    return CHIMERA_BRIDGE_OK;
}

float chimera_bridge_mirror_get(const ChimeraBridgeMirror *m, uint32_t slot)
{
    uint32_t bits;

    if (m == NULL || slot >= m->slot_count)
        return 0.0f;
    bits = atomic_load_explicit(&m->slots[slot], memory_order_relaxed);
    return bits_float(bits);
}

int chimera_bridge_mirror_set_phoneme(ChimeraBridgeMirror *m, uint32_t phoneme)
{
    if (m == NULL)
        return CHIMERA_BRIDGE_ERR_INVALID;
    atomic_store_explicit(&m->phoneme, phoneme, memory_order_relaxed);
    return CHIMERA_BRIDGE_OK;
}

uint32_t chimera_bridge_mirror_phoneme(const ChimeraBridgeMirror *m)
{
    if (m == NULL)
        return 0;
    return (uint32_t)atomic_load_explicit(&m->phoneme, memory_order_relaxed);
}

int chimera_bridge_mirror_set_generation(ChimeraBridgeMirror *m, uint32_t generation)
{
    if (m == NULL)
        return CHIMERA_BRIDGE_ERR_INVALID;
    atomic_store_explicit(&m->generation, generation, memory_order_relaxed);
    return CHIMERA_BRIDGE_OK;
}

uint32_t chimera_bridge_mirror_generation(const ChimeraBridgeMirror *m)
{
    if (m == NULL)
        return 0;
    return (uint32_t)atomic_load_explicit(&m->generation, memory_order_relaxed);
}

/* --------------------------------------------------------------- snapshot --- */

/* Slot frames start on a cache line so writer/reader copies do not share one.
 * The header is padded to exactly CHIMERA_BRIDGE_SNAPSHOT_ALIGN bytes and the
 * static asserts below pin that layout. */
#define CHIMERA_BRIDGE_SNAPSHOT_ALIGN 64u

struct ChimeraBridgeSnapshot {
    /* Per-slot sequence: odd while the writer is writing the slot, even when
     * the slot holds a complete frame; +2 per publication of that slot. The
     * per-slot counter (not one shared counter) is what lets a reader detect a
     * writer that wrapped back onto the slot it is currently copying: any
     * rewrite changes the value, and u64 does not wrap in practice. */
    atomic_uint_least64_t seq[2];
    /* 0 or 1: the slot readers should read. Release-stored by the writer after
     * the slot's even mark; acquire-loaded by the reader. */
    atomic_uint_least32_t published;
    uint32_t byte_size;
    unsigned char padding[CHIMERA_BRIDGE_SNAPSHOT_ALIGN - 2 * sizeof(atomic_uint_least64_t)
                          - sizeof(atomic_uint_least32_t) - sizeof(uint32_t)];
    /* 2 * round_up(byte_size, 64) bytes of frame storage. */
    unsigned char slots[];
};

_Static_assert(sizeof(atomic_uint_least64_t) == 8, "snapshot layout needs 64-bit sequence words");
_Static_assert(sizeof(atomic_uint_least32_t) == 4, "snapshot layout needs 32-bit index");
_Static_assert(offsetof(struct ChimeraBridgeSnapshot, slots) == CHIMERA_BRIDGE_SNAPSHOT_ALIGN,
               "snapshot slot data must start on a cache line");

static size_t snapshot_slot_size(const ChimeraBridgeSnapshot *s)
{
    size_t bs = s->byte_size;
    return (bs + (CHIMERA_BRIDGE_SNAPSHOT_ALIGN - 1)) & ~(size_t)(CHIMERA_BRIDGE_SNAPSHOT_ALIGN - 1);
}

static unsigned char *snapshot_slot(ChimeraBridgeSnapshot *s, uint32_t i)
{
    return s->slots + (size_t)i * snapshot_slot_size(s);
}

static const unsigned char *snapshot_slot_const(const ChimeraBridgeSnapshot *s, uint32_t i)
{
    return s->slots + (size_t)i * snapshot_slot_size(s);
}

ChimeraBridgeSnapshot *chimera_bridge_snapshot_create(uint32_t byte_size)
{
    ChimeraBridgeSnapshot *s;
    size_t slot_size;

    if (byte_size == 0 || byte_size > CHIMERA_BRIDGE_SNAPSHOT_BYTES_MAX)
        return NULL;
    slot_size = ((size_t)byte_size + (CHIMERA_BRIDGE_SNAPSHOT_ALIGN - 1))
                & ~(size_t)(CHIMERA_BRIDGE_SNAPSHOT_ALIGN - 1);
    s = malloc(offsetof(struct ChimeraBridgeSnapshot, slots) + 2 * slot_size);
    if (s == NULL)
        return NULL;
    atomic_init(&s->seq[0], 0);     /* even: both slots stable before first use */
    atomic_init(&s->seq[1], 0);
    atomic_init(&s->published, 0);
    s->byte_size = byte_size;
    /* Zeroed frames + published slot 0: the very first read succeeds with an
     * all-zero snapshot, so the UI never has to special-case "no data yet". */
    memset(snapshot_slot(s, 0), 0, slot_size);
    memset(snapshot_slot(s, 1), 0, slot_size);
    return s;
}

void chimera_bridge_snapshot_destroy(ChimeraBridgeSnapshot *s)
{
    free(s);
}

uint32_t chimera_bridge_snapshot_byte_size(const ChimeraBridgeSnapshot *s)
{
    return s == NULL ? 0 : s->byte_size;
}

int chimera_bridge_snapshot_publish(ChimeraBridgeSnapshot *s, const void *data)
{
    uint64_t write_seq;
    uint32_t w;

    if (s == NULL || data == NULL)
        return CHIMERA_BRIDGE_ERR_INVALID;
    /* Single writer: which slot is unpublished is the writer's own knowledge,
     * so a relaxed read suffices — only this thread writes `published`. */
    w = 1u - (uint32_t)atomic_load_explicit(&s->published, memory_order_relaxed);
    write_seq = atomic_load_explicit(&s->seq[w], memory_order_relaxed) + 1; /* becomes odd */
    /* Mark "being written" (odd). Relaxed is enough for the store itself, but
     * the release fence right after is load-bearing: it forbids the frame
     * writes below from becoming visible before the odd mark is, which is what
     * lets a reader's sequence re-check detect a wrap onto its slot (see the
     * ordering note in the file header). */
    atomic_store_explicit(&s->seq[w], write_seq, memory_order_relaxed);
    atomic_thread_fence(memory_order_release);
    memcpy(snapshot_slot(s, w), data, s->byte_size);
    /* Even again: release store publishes the frame bytes to whoever acquires
     * this sequence value. */
    atomic_store_explicit(&s->seq[w], write_seq + 1, memory_order_release);
    /* Flip last, with release: once a reader sees the new index, the completed
     * frame is visible in the slot it names. */
    atomic_store_explicit(&s->published, w, memory_order_release);
    return CHIMERA_BRIDGE_OK;
}

int chimera_bridge_snapshot_copy_latest(const ChimeraBridgeSnapshot *s, void *out)
{
    int attempt;

    if (s == NULL || out == NULL)
        return 0;
    for (attempt = 0; attempt < CHIMERA_BRIDGE_SNAPSHOT_COPY_ATTEMPTS; attempt++) {
        uint32_t idx = (uint32_t)atomic_load_explicit(&s->published, memory_order_acquire);
        uint64_t seq_before = atomic_load_explicit(&s->seq[idx], memory_order_acquire);
        /* Acquire on seq_before pairs with the writer's release even-store:
         * everything it published in that slot is visible for this copy. If
         * the slot is somehow mid-write, skip the attempt — never copy it. */
        if ((seq_before & 1u) == 0) {
            memcpy(out, snapshot_slot_const(s, idx), s->byte_size);
            /* Validate after the copy: same sequence value and still the same
             * published index. A writer that wrapped onto this slot mid-copy
             * (published the other slot, then rewrote ours) changes the slot's
             * sequence and/or the index — detected here, copy discarded.
             * The acquire fence is load-bearing on arm64/POWER: the copy's
             * plain loads may otherwise be delayed PAST the sequence re-read
             * (weak CPUs reorder load-load), so the re-read could observe the
             * pre-write sequence while the copy picks up post-write bytes —
             * a torn frame accepted. The fence pins the copy loads before the
             * validation loads; x86 TSO does this implicitly. */
            atomic_thread_fence(memory_order_acquire);
            uint64_t seq_after = atomic_load_explicit(&s->seq[idx], memory_order_acquire);
            uint32_t idx_after = (uint32_t)atomic_load_explicit(&s->published, memory_order_acquire);
            if (seq_after == seq_before && idx_after == idx)
                return 1;
        }
        /* Torn or overwritten: bounded retry, no waiting, no allocation. */
    }
    return 0;
}
