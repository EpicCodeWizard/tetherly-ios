#include "camerafy_rt.h"

#include <stdlib.h>
#include <string.h>

cf_ring *cf_ring_create(uint64_t capacity_pow2) {
    cf_ring *r = NULL;
    if (posix_memalign((void **)&r, 64, sizeof(cf_ring)) != 0) return NULL;
    memset(r, 0, sizeof(*r));
    r->mask = capacity_pow2 - 1;
    size_t bytes = capacity_pow2 * sizeof(cf_frame_times);
    if (posix_memalign((void **)&r->slots, 64, bytes) != 0) {
        free(r);
        return NULL;
    }
    memset(r->slots, 0, bytes);
    return r;
}

uint64_t *cf_counters_create(void) {
    uint64_t *c = NULL;
    if (posix_memalign((void **)&c, 64, CF_C_COUNT * sizeof(uint64_t)) != 0) return NULL;
    memset(c, 0, CF_C_COUNT * sizeof(uint64_t));
    return c;
}
