#ifndef CF_PACE_H
#define CF_PACE_H

// Lock-free helpers for the frame path; pure C atomics, host-tested on Linux.

#include <stdbool.h>
#include <stdint.h>

// Frames handed to the encoder whose output callback has not run yet. Every one of them holds a
// camera buffer, so a stalled encoder starves the capture pool and queues stale frames.
typedef struct {
    int32_t inflight;
} cf_inflight;

static inline bool cf_inflight_admit(cf_inflight *g, uint32_t limit) {
    return limit == 0 || __atomic_load_n(&g->inflight, __ATOMIC_ACQUIRE) < (int32_t)limit;
}

// Call before EncodeFrame: the output callback can run before EncodeFrame returns.
static inline void cf_inflight_submitted(cf_inflight *g) { __atomic_add_fetch(&g->inflight, 1, __ATOMIC_ACQ_REL); }

// Once per frame from the output callback, and after a failed submit. Never goes below zero, so a
// late callback from a session that was already reset is harmless.
static inline void cf_inflight_done(cf_inflight *g) {
    int32_t cur = __atomic_load_n(&g->inflight, __ATOMIC_RELAXED);
    while (cur > 0 && !__atomic_compare_exchange_n(&g->inflight, &cur, cur - 1, true, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {}
}

// A new session: whatever the old one had in flight will never be counted down reliably.
static inline void cf_inflight_reset(cf_inflight *g) { __atomic_store_n(&g->inflight, 0, __ATOMIC_RELEASE); }

static inline int32_t cf_inflight_count(cf_inflight *g) { return __atomic_load_n(&g->inflight, __ATOMIC_RELAXED); }

// Coalesced wake-up: many producers, one sleeper. A producer publishes its data first, then calls
// cf_wake_arm; only the call that returns true has to signal (one pipe write). The sleeper calls
// cf_wake_clear after waking and before reading the data, so a producer that saw the flag set is
// guaranteed to have its data seen.
typedef struct {
    uint32_t pending;
} cf_wake;

static inline bool cf_wake_arm(cf_wake *w) { return __atomic_exchange_n(&w->pending, 1, __ATOMIC_ACQ_REL) == 0; }

static inline void cf_wake_clear(cf_wake *w) { (void)__atomic_exchange_n(&w->pending, 0, __ATOMIC_ACQ_REL); }

#endif
