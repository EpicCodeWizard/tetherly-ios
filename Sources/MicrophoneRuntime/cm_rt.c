#include "cm_rt.h"

#include <stdlib.h>
#include <string.h>

cm_ring *cm_ring_create(uint64_t capacity_pow2) {
    cm_ring *r = NULL;
    if (posix_memalign((void **)&r, 64, sizeof(cm_ring)) != 0) return NULL;
    memset(r, 0, sizeof(*r));
    r->mask = capacity_pow2 - 1;
    size_t bytes = capacity_pow2 * sizeof(cm_packet_times);
    if (posix_memalign((void **)&r->slots, 64, bytes) != 0) {
        free(r);
        return NULL;
    }
    memset(r->slots, 0, bytes);
    return r;
}

cm_byte_ring *cm_byte_ring_create(uint64_t capacity_pow2) {
    cm_byte_ring *r = NULL;
    if (posix_memalign((void **)&r, 64, sizeof(cm_byte_ring)) != 0) return NULL;
    memset(r, 0, sizeof(*r));
    r->mask = capacity_pow2 - 1;
    if (posix_memalign((void **)&r->bytes, 64, capacity_pow2) != 0) {
        free(r);
        return NULL;
    }
    memset(r->bytes, 0, capacity_pow2);  // fault the pages in now, not on the audio thread
    return r;
}

bool cm_byte_ring_write(cm_byte_ring *r, const void *p, uint64_t n) {
    uint64_t head = __atomic_load_n(&r->head, __ATOMIC_RELAXED);
    uint64_t tail = __atomic_load_n(&r->tail, __ATOMIC_ACQUIRE);
    const uint64_t cap = r->mask + 1;
    if (n > cap - (head - tail)) return false;
    const uint64_t at = head & r->mask;
    const uint64_t first = n < cap - at ? n : cap - at;
    memcpy(r->bytes + at, p, first);
    if (n > first) memcpy(r->bytes, (const uint8_t *)p + first, n - first);
    __atomic_store_n(&r->head, head + n, __ATOMIC_RELEASE);
    return true;
}

uint64_t cm_byte_ring_read(cm_byte_ring *r, void *out, uint64_t cap) {
    uint64_t tail = __atomic_load_n(&r->tail, __ATOMIC_RELAXED);
    uint64_t head = __atomic_load_n(&r->head, __ATOMIC_ACQUIRE);
    uint64_t n = head - tail;
    if (n > cap) n = cap;
    if (!n) return 0;
    const uint64_t size = r->mask + 1;
    const uint64_t at = tail & r->mask;
    const uint64_t first = n < size - at ? n : size - at;
    memcpy(out, r->bytes + at, first);
    if (n > first) memcpy((uint8_t *)out + first, r->bytes, n - first);
    __atomic_store_n(&r->tail, tail + n, __ATOMIC_RELEASE);
    return n;
}

void cm_byte_ring_clear(cm_byte_ring *r) {
    __atomic_store_n(&r->tail, __atomic_load_n(&r->head, __ATOMIC_ACQUIRE), __ATOMIC_RELEASE);
}

uint64_t *cm_counters_create(void) {
    uint64_t *c = NULL;
    if (posix_memalign((void **)&c, 64, CM_C_COUNT * sizeof(uint64_t)) != 0) return NULL;
    memset(c, 0, CM_C_COUNT * sizeof(uint64_t));
    return c;
}
