#ifndef CAMERAFY_RT_H
#define CAMERAFY_RT_H

#include <stdbool.h>
#include <stdint.h>

// Per-frame record in mach_continuous_time ticks (PTS is a raw host-clock CMTime); 0 = stage
// never reached. Passed by value so the frame path never touches the heap.
typedef struct {
    uint64_t seq;            // capture sequence within `generation`
    uint64_t generation;
    int64_t pts_value;
    int32_t pts_timescale;
    uint32_t frame_id;       // 0 unless the frame was written to a video client
    uint64_t delegate_entry;
    uint64_t delegate_exit;  // capture ring only
    uint64_t encode_submit;
    uint64_t encode_first_callback;
    uint64_t encode_last_callback;
    uint64_t first_byte;
    uint64_t last_byte;
    uint32_t encoded_bytes;  // encoder output, AVCC
    uint32_t frame_bytes;    // Annex-B bytes written, SEI/SPS/PPS/AUD included
    uint16_t slice_count;
    uint8_t is_idr;
    uint8_t flags;           // CF_F_*
    uint32_t callbacks;
} cf_frame_times;

#define CF_F_SENT 1
#define CF_F_ENC_DROPPED 2
#define CF_F_ENC_ERROR 4
#define CF_F_AWAIT_IDR 8
#define CF_F_SEND_FAILED 16

// SPSC ring; head and tail on separate cache lines so they never false-share. Drops on overflow.
typedef struct {
    uint64_t head;
    uint64_t pad0[7];
    uint64_t tail;
    uint64_t pad1[7];
    uint64_t mask;
    cf_frame_times *slots;
} cf_ring;

cf_ring *cf_ring_create(uint64_t capacity_pow2);

static inline bool cf_ring_push(cf_ring *r, const cf_frame_times *t) {
    uint64_t head = __atomic_load_n(&r->head, __ATOMIC_RELAXED);
    uint64_t tail = __atomic_load_n(&r->tail, __ATOMIC_ACQUIRE);
    if (head - tail > r->mask) return false;
    r->slots[head & r->mask] = *t;
    __atomic_store_n(&r->head, head + 1, __ATOMIC_RELEASE);
    return true;
}

static inline bool cf_ring_pop(cf_ring *r, cf_frame_times *out) {
    uint64_t tail = __atomic_load_n(&r->tail, __ATOMIC_RELAXED);
    uint64_t head = __atomic_load_n(&r->head, __ATOMIC_ACQUIRE);
    if (tail == head) return false;
    *out = r->slots[tail & r->mask];
    __atomic_store_n(&r->tail, tail + 1, __ATOMIC_RELEASE);
    return true;
}

// Relaxed counters: written by the frame path and the transport thread, sampled by telemetry.
#define CF_C_FRAMES 0
#define CF_C_DROP_LATE 1
#define CF_C_DROP_OUT_OF_BUFFERS 2
#define CF_C_DROP_DISCONTINUITY 3
#define CF_C_DROP_OTHER 4
#define CF_C_RING_OVERFLOW 5
#define CF_C_GENERATION 6
#define CF_C_ENC_SUBMIT_ERR 7
#define CF_C_ENC_DROPPED 8
#define CF_C_ENC_ERROR 9
#define CF_C_ENC_FRAMES 10
#define CF_C_IDR_FRAMES 11
#define CF_C_EXTRA_CALLBACKS 12     // >1 output callback for one frame: progressive slices
#define CF_C_MAX_CB_SPREAD 13       // ticks between first and last callback of one frame (max)
#define CF_C_NONCONTIG 14
#define CF_C_AWAIT_SKIP 15          // encoded P frames not sent while a new client waits for its IDR
#define CF_C_VIDEO_FRAMES_SENT 16
#define CF_C_VIDEO_BYTES 17
#define CF_C_VIDEO_SEND_FAIL 18
#define CF_C_VIDEO_CONNECTS 19
#define CF_C_VIDEO_REFUSED 20
#define CF_C_SIDE_CONNECTS 21
#define CF_C_SIDE_REFUSED 22
#define CF_C_SIDE_DROPPED 23        // sideband messages dropped because the socket was backed up
#define CF_C_SIDE_RING_OVERFLOW 24
#define CF_C_STATS_RING_OVERFLOW 25
#define CF_C_SIDE_PROTO_ERR 26
#define CF_C_PINGS 27
#define CF_C_IDR_REQ_BASE 28        // 28..31: RequestIDR by reason 0..3 (reasons > 3 count as 0)
#define CF_C_CONGEST_SKIP 32        // frames not sent because the socket backlog exceeded the limit
#define CF_C_QUEUE_MAX 33           // largest socket backlog (SO_NWRITE bytes) seen before a write
#define CF_C_SEND_WAITS 34          // writes that hit EAGAIN and had to wait in poll()
#define CF_C_DECIMATED 35           // camera frames not encoded by the sensor-120 decimation
#define CF_C_PROFILE_REQUESTS 36    // SetProfile messages from the computer
#define CF_C_INFLIGHT_SKIP 37       // camera frames not submitted: the encoder already had the in-flight limit
#define CF_C_DURATION_RELOCKS 38    // frame durations found moved and locked again
#define CF_C_COUNT 40

uint64_t *cf_counters_create(void);

static inline void cf_counter_add(uint64_t *base, int32_t idx, uint64_t n) {
    __atomic_fetch_add(&base[idx], n, __ATOMIC_RELAXED);
}

static inline uint64_t cf_counter_load(const uint64_t *base, int32_t idx) {
    return __atomic_load_n(&base[idx], __ATOMIC_RELAXED);
}

#endif
