/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * ChimeraBridge: small C11 support primitives for a Swift AUv3 real-time adapter.
 *
 * Three primitives, all deliberately free of engine/DSP code and of any AU SDK
 * dependency, so they test as plain macOS C:
 *
 * - ChimeraBridgeQueue: a fixed-capacity, preallocated multi-producer /
 *   single-consumer command ring. Any number of non-realtime producer threads
 *   (UI, host callbacks) push commands; the single realtime consumer pops with a
 *   nonblocking try-pop that reports "no command" instead of waiting whenever the
 *   queue is empty or another thread holds the lock, and simply retries on the
 *   next render cycle. Refused pushes are counted in a lock-free atomic counter.
 *
 * - ChimeraBridgeMirror: fixed-count atomic float slots (a latest-value mirror
 *   addressed 0..N-1), plus an atomically published selected phoneme and a
 *   generation stamp. Every slot moves the exact 32-bit IEEE-754 representation,
 *   so -0.0, subnormals, infinities and quiet NaNs survive verbatim.
 *
 * - ChimeraBridgeSnapshot: a fixed-size two-slot seqlock for one realtime
 *   writer publishing a whole frame of bytes (e.g. a ChimeraHead snapshot) to
 *   one UI reader. The writer fills the currently unpublished slot and flips
 *   the published-slot index atomically; the reader copies the published slot
 *   and validates it against the slot sequence, so it never *returns* a torn
 *   frame — under a pathological writer that never leaves it alone it retries
 *   a bounded number of times and reports "nothing consistent this time".
 *
 * Threading contract (both contexts):
 *   - create/destroy run on one ordinary (non-realtime) thread and are the only
 *     operations that touch the allocator; nothing is allocated or freed after
 *     create.
 *   - Queue push is callable from any number of threads concurrently (it may
 *     briefly wait for the shared unfair lock — never call it on the audio
 *     thread).
 *   - Queue try_pop is for the single realtime consumer only (one thread, not
 *     reentrant); it never blocks and never allocates.
 *   - Mirror set/get are lock-free and safe from any thread, at any time after
 *     create.
 *   - Snapshot publish is for the single realtime writer only (one thread);
 *     copy_latest is for the single reader (one thread); both never block and
 *     never allocate. Destroy a snapshot only after both threads have stopped.
 *   - Destroy only when every user of the context is gone (for the queue: after
 *     the render block that captured it has been torn down).
 *
 * C11 (stdatomic use is confined to the implementation; this header is plain
 * stdint) and self-contained, so Swift can import it through a C target.
 * macOS-only in practice: the queue is built on os_unfair_lock.
 */
#ifndef CHIMERA_BRIDGE_H
#define CHIMERA_BRIDGE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Error codes: functions returning a status return CHIMERA_BRIDGE_OK (0) or a
 * negative error. try_pop is the exception (see its comment): 1/0/negative. */
#define CHIMERA_BRIDGE_OK 0
#define CHIMERA_BRIDGE_ERR_INVALID (-1) /* NULL handle/argument, bad capacity */
#define CHIMERA_BRIDGE_ERR_FULL (-2)    /* push: queue full; counted as a drop */

/* Sanity bounds so a bad capacity can neither overflow the allocation math nor
 * demand an absurd allocation: create returns NULL above these. Both bounds keep
 * the single context allocation at a few hundred MiB worst case. */
#define CHIMERA_BRIDGE_QUEUE_CAPACITY_MAX (1u << 24) /* commands (384 MiB worst case) */
#define CHIMERA_BRIDGE_MIRROR_SLOTS_MAX (1u << 24)   /* slots (64 MiB worst case) */

/* --------------------------------------------------------------- command --- */

/* One parameter command, moved by value into and out of the ring. The queue
 * never inspects the fields; the adapter gives them meaning. */
typedef struct ChimeraBridgeCommand {
    uint32_t kind;       /* adapter-defined command kind */
    uint32_t address;    /* NRPN/parameter address the command targets */
    uint32_t auxiliary;  /* adapter-defined extra payload (sub-index, channel, ...) */
    float value;         /* payload value; the bits are moved verbatim */
    uint64_t generation; /* producer-side sequence stamp, e.g. for ordering/liveliness */
} ChimeraBridgeCommand;

/* ----------------------------------------------------------------- queue --- */

/* Opaque; the ring storage is fixed-size and lives inside the context itself. */
typedef struct ChimeraBridgeQueue ChimeraBridgeQueue;

/* Create a queue holding at most `capacity` commands. One allocation, made
 * here, freed by destroy; capacity 0 or over CHIMERA_BRIDGE_QUEUE_CAPACITY_MAX
 * returns NULL, as does allocation failure. Call from a non-realtime thread. */
ChimeraBridgeQueue *chimera_bridge_queue_create(uint32_t capacity);

/* Free the queue and its storage. NULL is ignored. Only call once no producer
 * and no consumer can touch the queue anymore — the caller owns that lifetime. */
void chimera_bridge_queue_destroy(ChimeraBridgeQueue *q);

/* Producer side: any thread, any number of them concurrently. Copies `command`
 * into the ring (FIFO). Returns CHIMERA_BRIDGE_OK, CHIMERA_BRIDGE_ERR_INVALID
 * (NULL argument) or CHIMERA_BRIDGE_ERR_FULL when the queue currently holds
 * `capacity` commands — the command is refused and the dropped count grows by
 * one. Producers share one unfair lock, so a push may briefly wait for another
 * producer; critical sections are a bounded struct copy. */
int chimera_bridge_queue_push(ChimeraBridgeQueue *q, const ChimeraBridgeCommand *command);

/* Consumer side: the single realtime thread only. Pops the oldest command into
 * *out and returns 1. Returns 0 — without touching *out — when there is nothing
 * to do right now: either the queue is empty, or another thread held the lock
 * at that instant (trylock failure). Both mean the same thing for the adapter:
 * skip and retry on the next render cycle; nothing is ever waited for. Returns
 * a negative error only on NULL arguments (a caller bug, not a queue state). */
int chimera_bridge_queue_try_pop(ChimeraBridgeQueue *q, ChimeraBridgeCommand *out);

/* Total pushes refused with CHIMERA_BRIDGE_ERR_FULL since create, read with one
 * lock-free atomic load (any thread, including while producers run). Monotonic;
 * wraps at 2^32 like an unsigned counter. */
uint32_t chimera_bridge_queue_dropped(const ChimeraBridgeQueue *q);

/* The capacity the queue was created with; 0 for NULL. */
uint32_t chimera_bridge_queue_capacity(const ChimeraBridgeQueue *q);

/* ---------------------------------------------------------------- mirror --- */

/* Opaque; the slot array is fixed-size and lives inside the context itself. */
typedef struct ChimeraBridgeMirror ChimeraBridgeMirror;

/* Create `slot_count` float slots (addresses 0 .. slot_count-1) plus the
 * phoneme/generation selection words, all starting at zero bits (0.0f). One
 * allocation, freed by destroy; slot_count 0 or over CHIMERA_BRIDGE_MIRROR_SLOTS_MAX
 * returns NULL, as does allocation failure. Call from a non-realtime thread. */
ChimeraBridgeMirror *chimera_bridge_mirror_create(uint32_t slot_count);

/* Free the mirror. NULL is ignored. Same lifetime rule as the queue. */
void chimera_bridge_mirror_destroy(ChimeraBridgeMirror *m);

/* The slot count the mirror was created with; 0 for NULL. */
uint32_t chimera_bridge_mirror_slot_count(const ChimeraBridgeMirror *m);

/* Store the exact 32-bit representation of `value` in `slot` — bits in, bits
 * out: -0.0 stays -0.0, subnormals/infinities/quiet NaNs are untouched (the
 * adapter is responsible for mirroring only values it accepts; the bridge is a
 * verbatim bit pipe). Lock-free: one relaxed atomic store. Safe from any thread;
 * concurrent writers to the same slot simply race, last store wins, every store
 * is atomic (never a torn float). Returns CHIMERA_BRIDGE_OK or
 * CHIMERA_BRIDGE_ERR_INVALID (NULL mirror or slot out of range; nothing stored). */
int chimera_bridge_mirror_set(ChimeraBridgeMirror *m, uint32_t slot, float value);

/* Read `slot` back, lock-free: one relaxed atomic load. Untouched slots (and a
 * NULL mirror or an out-of-range slot, for RT-call convenience) read 0.0f. */
float chimera_bridge_mirror_get(const ChimeraBridgeMirror *m, uint32_t slot);

/* The adapter's selected phoneme index, and a generation stamp the writer bumps
 * (e.g. per selection change). Two independent atomic words: a realtime reader
 * that needs a consistent pair loads generation, then phoneme, then generation
 * again, and retries on a mismatch. Setters return CHIMERA_BRIDGE_OK or
 * CHIMERA_BRIDGE_ERR_INVALID (NULL mirror); getters return 0 for NULL. */
int chimera_bridge_mirror_set_phoneme(ChimeraBridgeMirror *m, uint32_t phoneme);
uint32_t chimera_bridge_mirror_phoneme(const ChimeraBridgeMirror *m);
int chimera_bridge_mirror_set_generation(ChimeraBridgeMirror *m, uint32_t generation);
uint32_t chimera_bridge_mirror_generation(const ChimeraBridgeMirror *m);

/* -------------------------------------------------------------- snapshot --- */

/* Sanity bound for one frame's size: create returns NULL above it (two slots
 * are preallocated, so the worst-case context is a little over 512 MiB). */
#define CHIMERA_BRIDGE_SNAPSHOT_BYTES_MAX (1u << 28)

/* How many times copy_latest retries a torn/overwritten read before giving up
 * for this call. Each attempt is one nonblocking copy attempt; under a
 * pathological writer that continuously wraps onto the reader's slot the whole
 * call may return 0 — the caller simply tries again next frame. */
#define CHIMERA_BRIDGE_SNAPSHOT_COPY_ATTEMPTS 8

/* Opaque; both frame slots are fixed-size and live inside the context itself. */
typedef struct ChimeraBridgeSnapshot ChimeraBridgeSnapshot;

/* Create a snapshot frame buffer carrying `byte_size` bytes per frame. Two
 * slots are preallocated and zeroed, and a zeroed frame counts as published,
 * so the very first copy_latest succeeds with zeros. One allocation, freed by
 * destroy; byte_size 0 or over CHIMERA_BRIDGE_SNAPSHOT_BYTES_MAX returns NULL,
 * as does allocation failure. Call from a non-realtime thread. */
ChimeraBridgeSnapshot *chimera_bridge_snapshot_create(uint32_t byte_size);

/* Free the snapshot. NULL is ignored. Only call once the writer and the reader
 * have both stopped — there is no protection against destruction during use. */
void chimera_bridge_snapshot_destroy(ChimeraBridgeSnapshot *s);

/* The frame size the snapshot was created with; 0 for NULL. */
uint32_t chimera_bridge_snapshot_byte_size(const ChimeraBridgeSnapshot *s);

/* Writer side: the single realtime writer only. Publishes the frame at `data`
 * (which must point to at least byte_size bytes) by filling the currently
 * unpublished slot and then atomically flipping the published-slot index, so
 * the previous frame stays intact and readable while this one is written.
 * Nonblocking, no allocation, no lock. Returns CHIMERA_BRIDGE_OK or
 * CHIMERA_BRIDGE_ERR_INVALID (NULL argument; nothing published). */
int chimera_bridge_snapshot_publish(ChimeraBridgeSnapshot *s, const void *data);

/* Reader side: the single UI reader. Copies the latest consistently published
 * frame into `out` (at least byte_size bytes) and returns 1. Returns 0 without
 * touching *out when no consistent copy could be taken: NULL arguments, or the
 * writer kept invalidating the reader's slot for all
 * CHIMERA_BRIDGE_SNAPSHOT_COPY_ATTEMPTS bounded retries (each retry is one
 * fresh nonblocking attempt; there is no waiting or allocation). A torn frame
 * is never returned: every accepted copy passed the sequence re-validation. */
int chimera_bridge_snapshot_copy_latest(const ChimeraBridgeSnapshot *s, void *out);

#ifdef __cplusplus
}
#endif

#endif /* CHIMERA_BRIDGE_H */
