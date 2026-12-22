/* SPDX-License-Identifier: MIT
 * Copyright (c) 2026 mini-chimera-nrpn-poc contributors
 *
 * Scenario test executable for ChimeraBridge (Sources/ChimeraBridge).
 *
 * Usage: test_bridge <scenario>     run one scenario
 *        test_bridge --list         print one "name<TAB>expected_check_count" line
 *
 * Same contract as engine/tests/test_engine.c (see Scripts/run_tests.py):
 * a scenario prints "CHECKS <actual>" and exits 0 on success; any failed check
 * reports to stderr and exits 1. The runner discovers scenarios from --list,
 * runs them in parallel, and requires the reported CHECKS count to equal the
 * listed expectation. Scenarios are independent (each builds its own queue /
 * mirror contexts) so they can run in parallel.
 *
 * The `producers` and `contention` scenarios use pthreads for concurrent
 * producers; everything else is single-threaded and fully deterministic.
 * `contention` exercises the realtime try-pop during a producer storm: the
 * deterministic properties are complete drain, per-producer FIFO order, zero
 * drops, and a generous wall bound per try_pop call (trylock cannot block; the
 * bound only catches something absurd, since a push's critical section is a
 * bounded copy — it is deliberately loose to stay flake-free under load).
 *
 * `snapshot` checks the two-slot seqlock single-threaded (initial zeroed frame,
 * guards, sequential publication through alternating slots, exact pattern
 * matches). `snapshot_storm` runs one realtime-style writer thread publishing
 * 20000 frames against this thread as the UI reader: every accepted copy must
 * be internally consistent (magic constant, two redundant generation fields,
 * counter, checksum), generations must be non-decreasing (never a stale slot
 * replay), and the reader must converge on the final generation once the writer
 * has stopped — with a deadline guard so a broken retry path fails loudly
 * instead of hanging the runner.
 *
 * Build (from the repo root; macOS, C11, no external dependencies):
 *   cc -O2 -Wall -Wextra \
 *     -I Sources/ChimeraBridge/include \
 *     Sources/ChimeraBridge/ChimeraBridge.c Tests/ChimeraBridgeTests/test_bridge.c \
 *     -o test_bridge -lpthread
 * then: python3 Scripts/run_tests.py test_bridge
 */
#include "ChimeraBridge.h"

#include <float.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int g_checks = 0;

#define CHECK(cond)                                                                          \
    do {                                                                                     \
        g_checks++;                                                                          \
        if (!(cond)) {                                                                       \
            fprintf(stderr, "FAIL (%s:%d): %s\n", __FILE__, __LINE__, #cond);                \
            exit(1);                                                                         \
        }                                                                                   \
    } while (0)

/* Exact float bits, for roundtrip comparisons that never go through float
 * arithmetic (which could canonicalise NaNs or fold -0.0 into +0.0). */
static uint32_t fbits(float f)
{
    uint32_t u;
    memcpy(&u, &f, sizeof u);
    return u;
}

static double now_s(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

/* ------------------------------------------------------- producer helpers --- */

#define MAX_PRODUCERS 4

/* Each producer pushes its burst as (address = its id, auxiliary = sequence
 * 0..burst-1, generation = id<<32 | seq, value = seq * 0.5), all fit by design,
 * so `failures` must stay 0. */
struct producer_arg {
    ChimeraBridgeQueue *q;
    unsigned id;
    unsigned burst;
    unsigned long failures;
};

static void *producer_main(void *argp)
{
    struct producer_arg *a = (struct producer_arg *)argp;
    unsigned s;

    for (s = 0; s < a->burst; s++) {
        ChimeraBridgeCommand c;
        c.kind = 1;
        c.address = a->id;
        c.auxiliary = s;
        c.value = (float)s * 0.5f;
        c.generation = ((uint64_t)a->id << 32) | (uint64_t)s;
        if (chimera_bridge_queue_push(a->q, &c) != CHIMERA_BRIDGE_OK)
            a->failures++;
    }
    return NULL;
}

/* Consumed-command bookkeeping: every command must match its (id, seq) payload
 * exactly and arrive in each producer's own sequence order (FIFO per producer;
 * producers interleave freely). Accumulated into flags so the scenario's CHECK
 * count stays fixed regardless of the interleaving actually observed. */
struct stream_stat {
    uint32_t last_seq[MAX_PRODUCERS];
    uint32_t count[MAX_PRODUCERS];
    int ok;
};

static void stream_note(struct stream_stat *st, const ChimeraBridgeCommand *c)
{
    uint32_t id = c->address;

    if (id >= MAX_PRODUCERS || c->kind != 1
        || c->generation != (((uint64_t)id << 32) | (uint64_t)c->auxiliary)
        || c->value != (float)c->auxiliary * 0.5f
        || c->auxiliary != st->last_seq[id]) {
        st->ok = 0;
        return;
    }
    st->last_seq[id] = c->auxiliary + 1;
    st->count[id]++;
}

/* ------------------------------------------------------------------ scenarios --- */

/* 70 checks */
static void scenario_fifo(void)
{
    ChimeraBridgeCommand c = {0, 0, 0, 0.0f, 0};
    ChimeraBridgeCommand out;
    ChimeraBridgeQueue *q = chimera_bridge_queue_create(4);
    uint32_t i;

    CHECK(q != NULL);
    /* argument guards */
    CHECK(chimera_bridge_queue_create(0) == NULL);
    CHECK(chimera_bridge_queue_push(NULL, &c) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(chimera_bridge_queue_push(q, NULL) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(chimera_bridge_queue_try_pop(NULL, &out) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(chimera_bridge_queue_try_pop(q, NULL) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(chimera_bridge_queue_capacity(q) == 4);
    CHECK(chimera_bridge_queue_capacity(NULL) == 0);
    CHECK(chimera_bridge_queue_dropped(q) == 0);
    /* empty queue: "no command right now", not an error */
    CHECK(chimera_bridge_queue_try_pop(q, &out) == 0);
    /* exactly capacity commands go in and come back in FIFO order, whole */
    for (i = 0; i < 4; i++) {
        c.kind = 7;
        c.address = 100u + i;
        c.auxiliary = i;
        c.value = (float)i * 0.25f;
        c.generation = 1000u + i;
        CHECK(chimera_bridge_queue_push(q, &c) == CHIMERA_BRIDGE_OK);
    }
    for (i = 0; i < 4; i++) {
        CHECK(chimera_bridge_queue_try_pop(q, &out) == 1);
        CHECK(out.kind == 7);
        CHECK(out.address == 100u + i);
        CHECK(out.auxiliary == i);
        CHECK(out.value == (float)i * 0.25f);
        CHECK(out.generation == 1000u + i);
    }
    CHECK(chimera_bridge_queue_try_pop(q, &out) == 0);
    CHECK(chimera_bridge_queue_dropped(q) == 0);
    chimera_bridge_queue_destroy(q);
    chimera_bridge_queue_destroy(NULL); /* no-op */

    /* the ring wraps: alternate one push / one pop well past capacity, the
     * queue never holds more than one command and order never slips */
    q = chimera_bridge_queue_create(3);
    CHECK(q != NULL);
    for (i = 0; i < 9; i++) {
        c.kind = 3;
        c.address = 5u;
        c.auxiliary = i;
        c.value = -1.0f - (float)i;
        c.generation = i;
        CHECK(chimera_bridge_queue_push(q, &c) == CHIMERA_BRIDGE_OK);
        CHECK(chimera_bridge_queue_try_pop(q, &out) == 1);
        CHECK(out.auxiliary == i && out.value == -1.0f - (float)i);
    }
    CHECK(chimera_bridge_queue_try_pop(q, &out) == 0);
    CHECK(chimera_bridge_queue_dropped(q) == 0);
    chimera_bridge_queue_destroy(q);
}

/* 36 checks */
static void scenario_full_drop(void)
{
    ChimeraBridgeCommand c, out;
    ChimeraBridgeQueue *q = chimera_bridge_queue_create(8);
    uint32_t i;

    CHECK(q != NULL);
    /* fill exactly */
    for (i = 0; i < 8; i++) {
        c.kind = 2;
        c.address = 200u + i;
        c.auxiliary = 0;
        c.value = (float)i;
        c.generation = i;
        CHECK(chimera_bridge_queue_push(q, &c) == CHIMERA_BRIDGE_OK);
    }
    /* overflow is refused, one drop per refusal, the survivors untouched */
    c.kind = 9;
    c.address = 999u;
    for (i = 0; i < 3; i++) {
        c.generation = 500u + i;
        CHECK(chimera_bridge_queue_push(q, &c) == CHIMERA_BRIDGE_ERR_FULL);
    }
    CHECK(chimera_bridge_queue_dropped(q) == 3);
    /* the first eight are still there, in order; the refused ones are gone */
    for (i = 0; i < 8; i++) {
        CHECK(chimera_bridge_queue_try_pop(q, &out) == 1);
        CHECK(out.address == 200u + i);
    }
    CHECK(chimera_bridge_queue_try_pop(q, &out) == 0);
    CHECK(chimera_bridge_queue_dropped(q) == 3);
    /* the queue is usable again and the counter keeps counting, not resetting */
    c.address = 208u;
    c.generation = 600u;
    CHECK(chimera_bridge_queue_push(q, &c) == CHIMERA_BRIDGE_OK);
    CHECK(chimera_bridge_queue_dropped(q) == 3);
    CHECK(chimera_bridge_queue_try_pop(q, &out) == 1);
    CHECK(out.address == 208u);
    CHECK(chimera_bridge_queue_dropped(NULL) == 0);
    chimera_bridge_queue_destroy(q);
}

/* 18 checks */
static void scenario_producers(void)
{
    ChimeraBridgeCommand out;
    ChimeraBridgeQueue *q;
    pthread_t th[MAX_PRODUCERS];
    struct producer_arg args[MAX_PRODUCERS];
    struct stream_stat st;
    unsigned long failures = 0;
    unsigned i;
    long drained = 0;

    /* capacity == total pushed: nothing can be refused even though the
     * producers contend, so all outcomes are deterministic */
    q = chimera_bridge_queue_create(MAX_PRODUCERS * 500);
    CHECK(q != NULL);
    for (i = 0; i < MAX_PRODUCERS; i++) {
        args[i].q = q;
        args[i].id = i;
        args[i].burst = 500;
        args[i].failures = 0;
    }
    for (i = 0; i < MAX_PRODUCERS; i++)
        CHECK(pthread_create(&th[i], NULL, producer_main, &args[i]) == 0);
    for (i = 0; i < MAX_PRODUCERS; i++)
        CHECK(pthread_join(th[i], NULL) == 0);
    for (i = 0; i < MAX_PRODUCERS; i++)
        failures += args[i].failures;
    CHECK(failures == 0);
    CHECK(chimera_bridge_queue_dropped(q) == 0);

    st.ok = 1;
    for (i = 0; i < MAX_PRODUCERS; i++) {
        st.last_seq[i] = 0;
        st.count[i] = 0;
    }
    while (drained < MAX_PRODUCERS * 500 && chimera_bridge_queue_try_pop(q, &out) == 1) {
        stream_note(&st, &out);
        drained++;
    }
    CHECK(drained == MAX_PRODUCERS * 500); /* every command delivered exactly once */
    CHECK(st.ok);                          /* payload intact, per-producer FIFO held */
    for (i = 0; i < MAX_PRODUCERS; i++)
        CHECK(st.count[i] == 500);
    CHECK(chimera_bridge_queue_try_pop(q, &out) == 0); /* nothing left over */
    chimera_bridge_queue_destroy(q);
}

/* 18 checks */
static void scenario_contention(void)
{
    ChimeraBridgeCommand out;
    ChimeraBridgeQueue *q;
    pthread_t th[MAX_PRODUCERS];
    struct producer_arg args[MAX_PRODUCERS];
    struct stream_stat st;
    unsigned long failures = 0;
    unsigned i;
    long drained = 0, skipped = 0;
    double max_call_s = 0.0;
    double deadline;

    /* capacity above the total: no drops can occur, so drain completeness and
     * per-producer order stay deterministic; the try-pop is exercised *while*
     * the producers hold the lock in bursts, where it must never wait */
    q = chimera_bridge_queue_create(4096);
    CHECK(q != NULL);
    for (i = 0; i < MAX_PRODUCERS; i++) {
        args[i].q = q;
        args[i].id = i;
        args[i].burst = 1000;
        args[i].failures = 0;
    }
    for (i = 0; i < MAX_PRODUCERS; i++)
        CHECK(pthread_create(&th[i], NULL, producer_main, &args[i]) == 0);

    /* realtime-style consumer: try_pop only, in a tight loop, tracking the
     * worst single-call duration. Bounded by a deadline so a broken (blocking
     * or starved) implementation fails loudly instead of hanging the runner. */
    deadline = now_s() + 15.0;
    st.ok = 1;
    for (i = 0; i < MAX_PRODUCERS; i++) {
        st.last_seq[i] = 0;
        st.count[i] = 0;
    }
    while (drained < MAX_PRODUCERS * 1000) {
        struct timespec t0, t1;
        double call_s;
        int r;
        clock_gettime(CLOCK_MONOTONIC, &t0);
        r = chimera_bridge_queue_try_pop(q, &out);
        clock_gettime(CLOCK_MONOTONIC, &t1);
        call_s = (double)(t1.tv_sec - t0.tv_sec) + (double)(t1.tv_nsec - t0.tv_nsec) * 1e-9;
        if (call_s > max_call_s)
            max_call_s = call_s;
        if (r == 1) {
            stream_note(&st, &out);
            drained++;
        } else {
            skipped++; /* empty or contended: retry next "render" (this loop) */
        }
        if (now_s() > deadline)
            break;
    }

    for (i = 0; i < MAX_PRODUCERS; i++)
        CHECK(pthread_join(th[i], NULL) == 0);
    for (i = 0; i < MAX_PRODUCERS; i++)
        failures += args[i].failures;
    CHECK(failures == 0);
    CHECK(drained == MAX_PRODUCERS * 1000); /* misses never lose commands */
    CHECK(st.ok);
    for (i = 0; i < MAX_PRODUCERS; i++)
        CHECK(st.count[i] == 1000);
    CHECK(chimera_bridge_queue_dropped(q) == 0);
    /* a single try_pop is one atomic trylock: it never blocks for long. The
     * bound is generous (scheduling hiccups under load) but far above anything
     * a bounded-copy critical section could make a caller wait through. */
    CHECK(max_call_s < 0.1);
    (void)skipped; /* observed, not asserted: contention timing is not deterministic */
    chimera_bridge_queue_destroy(q);
}

/* 58 checks */
static void scenario_mirror(void)
{
    /* the representations that break naive float mirrors: -0 must not fold to
     * +0, subnormals must not flush, infinities/NaN must not canonicalise */
    static const float VALUES[] = {
        -0.0f, 0.0f, 1.0f, -1.0f, 0.5f, 1234.5678f, FLT_MAX, -FLT_MAX,
        FLT_MIN, FLT_TRUE_MIN, -FLT_TRUE_MIN, INFINITY, -INFINITY, NAN,
    };
    atomic_uint_least32_t probe;
    ChimeraBridgeMirror *m;
    uint32_t i;

    CHECK(chimera_bridge_mirror_create(0) == NULL);
    CHECK(chimera_bridge_mirror_create(CHIMERA_BRIDGE_MIRROR_SLOTS_MAX + 1) == NULL);
    m = chimera_bridge_mirror_create(4);
    CHECK(m != NULL);
    CHECK(chimera_bridge_mirror_slot_count(m) == 4);
    CHECK(chimera_bridge_mirror_slot_count(NULL) == 0);
    /* the slot type is a lock-free atomic word (single instruction on arm64/x86_64) */
    atomic_init(&probe, 0);
    CHECK(atomic_is_lock_free(&probe));
    /* untouched slot reads positive zero, bit-exact */
    CHECK(fbits(chimera_bridge_mirror_get(m, 3)) == 0u);
    /* invalid addresses never touch memory and read as zero */
    CHECK(chimera_bridge_mirror_set(m, 4, 1.0f) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(fbits(chimera_bridge_mirror_get(m, 4)) == 0u);
    CHECK(chimera_bridge_mirror_set(NULL, 0, 1.0f) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(fbits(chimera_bridge_mirror_get(NULL, 0)) == 0u);
    /* slots are independent */
    CHECK(chimera_bridge_mirror_set(m, 1, 1.0f) == CHIMERA_BRIDGE_OK);
    CHECK(chimera_bridge_mirror_set(m, 2, -2.0f) == CHIMERA_BRIDGE_OK);
    CHECK(fbits(chimera_bridge_mirror_get(m, 1)) == fbits(1.0f));
    CHECK(fbits(chimera_bridge_mirror_get(m, 2)) == fbits(-2.0f));
    /* bit-exact roundtrip of every tricky representation */
    for (i = 0; i < sizeof VALUES / sizeof VALUES[0]; i++) {
        float v = VALUES[i];
        CHECK(chimera_bridge_mirror_set(m, 0, v) == CHIMERA_BRIDGE_OK);
        CHECK(fbits(chimera_bridge_mirror_get(m, 0)) == fbits(v));
    }
    /* and -0/+0 are provably distinct bit patterns in the slot */
    CHECK(chimera_bridge_mirror_set(m, 0, -0.0f) == CHIMERA_BRIDGE_OK);
    CHECK(fbits(chimera_bridge_mirror_get(m, 0)) == 0x80000000u);
    CHECK(chimera_bridge_mirror_set(m, 0, 0.0f) == CHIMERA_BRIDGE_OK);
    CHECK(fbits(chimera_bridge_mirror_get(m, 0)) == 0x00000000u);
    /* selection words: start at zero, update independently */
    CHECK(chimera_bridge_mirror_phoneme(m) == 0);
    CHECK(chimera_bridge_mirror_generation(m) == 0);
    CHECK(chimera_bridge_mirror_set_phoneme(m, 42) == CHIMERA_BRIDGE_OK);
    CHECK(chimera_bridge_mirror_phoneme(m) == 42);
    CHECK(chimera_bridge_mirror_generation(m) == 0);
    CHECK(chimera_bridge_mirror_set_generation(m, 7) == CHIMERA_BRIDGE_OK);
    CHECK(chimera_bridge_mirror_generation(m) == 7);
    CHECK(chimera_bridge_mirror_set_phoneme(NULL, 1) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(chimera_bridge_mirror_set_generation(NULL, 1) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(chimera_bridge_mirror_phoneme(NULL) == 0);
    CHECK(chimera_bridge_mirror_generation(NULL) == 0);
    chimera_bridge_mirror_destroy(m);
    chimera_bridge_mirror_destroy(NULL); /* no-op */
}

/* --------------------------------------------------- snapshot scenarios --- */

/* Payload for the snapshot storm: a frame is only consistent if the magic is
 * intact, the two redundant generation fields agree, and the counter and the
 * checksum both match their generation — a torn or mixed copy cannot pass. */
struct storm_payload {
    uint64_t magic;
    uint64_t gen;
    uint64_t gen_again; /* redundant copy of gen */
    uint64_t counter;   /* 3*gen + 7 */
    uint64_t check;     /* checksum over gen, magic, counter */
};

#define STORM_MAGIC 0xA5A55A5A5A5AA55Aull
#define STORM_GENERATIONS 20000

static void storm_fill(struct storm_payload *p, uint64_t gen)
{
    p->magic = STORM_MAGIC;
    p->gen = gen;
    p->gen_again = gen;
    p->counter = 3ull * gen + 7ull;
    p->check = gen ^ STORM_MAGIC ^ p->counter;
}

static int storm_consistent(const struct storm_payload *p)
{
    return p->magic == STORM_MAGIC && p->gen == p->gen_again
           && p->counter == 3ull * p->gen + 7ull
           && p->check == (p->gen ^ STORM_MAGIC ^ p->counter);
}

/* 40 checks */
static void scenario_snapshot(void)
{
    unsigned char data[256];
    unsigned char out[256];
    unsigned char small[61];
    ChimeraBridgeSnapshot *s;
    int zeroed, match;
    uint32_t i, g;

    CHECK(chimera_bridge_snapshot_create(0) == NULL);
    CHECK(chimera_bridge_snapshot_create(CHIMERA_BRIDGE_SNAPSHOT_BYTES_MAX + 1) == NULL);
    s = chimera_bridge_snapshot_create(sizeof out);
    CHECK(s != NULL);
    CHECK(chimera_bridge_snapshot_byte_size(s) == sizeof out);
    CHECK(chimera_bridge_snapshot_byte_size(NULL) == 0);
    /* initial snapshot: valid immediately, and zeroed, so first read succeeds */
    CHECK(chimera_bridge_snapshot_copy_latest(s, out) == 1);
    zeroed = 1;
    for (i = 0; i < sizeof out; i++)
        if (out[i] != 0)
            zeroed = 0;
    CHECK(zeroed);
    /* invalid arguments read as "nothing consistent", publish is rejected */
    CHECK(chimera_bridge_snapshot_copy_latest(NULL, out) == 0);
    CHECK(chimera_bridge_snapshot_copy_latest(s, NULL) == 0);
    CHECK(chimera_bridge_snapshot_publish(NULL, data) == CHIMERA_BRIDGE_ERR_INVALID);
    CHECK(chimera_bridge_snapshot_publish(s, NULL) == CHIMERA_BRIDGE_ERR_INVALID);
    /* sequential publication: the copy always matches the latest published
     * pattern exactly, whole, while the slots alternate underneath */
    for (g = 0; g < 8; g++) {
        for (i = 0; i < sizeof data; i++)
            data[i] = (unsigned char)(i * 13u + g);
        CHECK(chimera_bridge_snapshot_publish(s, data) == CHIMERA_BRIDGE_OK);
        CHECK(chimera_bridge_snapshot_copy_latest(s, out) == 1);
        match = 1;
        for (i = 0; i < sizeof data; i++)
            if (out[i] != (unsigned char)(i * 13u + g))
                match = 0;
        CHECK(match);
    }
    chimera_bridge_snapshot_destroy(s);
    chimera_bridge_snapshot_destroy(NULL); /* no-op */
    /* odd, non-word-aligned frame size roundtrips too */
    s = chimera_bridge_snapshot_create(sizeof small);
    CHECK(s != NULL);
    CHECK(chimera_bridge_snapshot_byte_size(s) == sizeof small);
    for (i = 0; i < sizeof small; i++)
        small[i] = (unsigned char)(i * 7u + 1u);
    CHECK(chimera_bridge_snapshot_publish(s, small) == CHIMERA_BRIDGE_OK);
    CHECK(chimera_bridge_snapshot_copy_latest(s, out) == 1);
    match = 1;
    for (i = 0; i < sizeof small; i++)
        if (out[i] != (unsigned char)(i * 7u + 1u))
            match = 0;
    CHECK(match);
    chimera_bridge_snapshot_destroy(s);
}

/* 8 checks */
struct storm_writer_arg {
    ChimeraBridgeSnapshot *s;
    unsigned long failures;
};

static void *storm_writer_main(void *argp)
{
    struct storm_writer_arg *a = (struct storm_writer_arg *)argp;
    struct storm_payload p;
    uint64_t g;

    for (g = 1; g <= STORM_GENERATIONS; g++) {
        storm_fill(&p, g);
        if (chimera_bridge_snapshot_publish(a->s, &p) != CHIMERA_BRIDGE_OK)
            a->failures++;
    }
    return NULL;
}

static void scenario_snapshot_storm(void)
{
    ChimeraBridgeSnapshot *s = chimera_bridge_snapshot_create(sizeof(struct storm_payload));
    pthread_t th;
    struct storm_writer_arg wa;
    struct storm_payload out;
    uint64_t last_gen = 0;
    int consistent = 1, monotonic = 1, seen_frame = 0;
    double deadline;

    CHECK(s != NULL);
    wa.s = s;
    wa.failures = 0;
    CHECK(pthread_create(&th, NULL, storm_writer_main, &wa) == 0);
    /* single UI reader: copy_latest in a loop, validating every accepted frame;
     * missed generations are fine (UI pacing), older ones are not. The very
     * first accepted copies may be the documented initial zeroed snapshot
     * (seq 0, stable): valid only before any real frame has been seen — a zero
     * frame afterwards would mean a slot regressed, which must fail. */
    deadline = now_s() + 15.0;
    for (;;) {
        if (chimera_bridge_snapshot_copy_latest(s, &out) == 1) {
            if (out.gen == 0 && out.magic == 0) {
                if (seen_frame)
                    consistent = 0;
            } else {
                if (!storm_consistent(&out))
                    consistent = 0;
                seen_frame = 1;
                if (out.gen < last_gen)
                    monotonic = 0;
                last_gen = out.gen;
                if (out.gen == STORM_GENERATIONS)
                    break;
            }
        }
        if (now_s() > deadline)
            break;
    }
    CHECK(pthread_join(th, NULL) == 0);
    CHECK(wa.failures == 0);
    CHECK(seen_frame);                    /* reader saw real frames, not just zeros */
    CHECK(last_gen == STORM_GENERATIONS); /* reader converged on the final frame */
    CHECK(consistent);                    /* no torn or mixed copy was ever accepted */
    CHECK(monotonic);                     /* never replayed an older generation */
    chimera_bridge_snapshot_destroy(s);
}

/* ------------------------------------------------------------------ the list --- */

static const struct {
    const char *name;
    int expected;
    void (*fn)(void);
} SCENARIOS[] = {
    {"fifo", 70, scenario_fifo},
    {"full_drop", 36, scenario_full_drop},
    {"producers", 18, scenario_producers},
    {"contention", 18, scenario_contention},
    {"mirror", 58, scenario_mirror},
    {"snapshot", 40, scenario_snapshot},
    {"snapshot_storm", 8, scenario_snapshot_storm},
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
