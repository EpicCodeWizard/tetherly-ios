#ifndef CM_RT_H
#define CM_RT_H

#include <stdbool.h>
#include <stdint.h>

// One record per hardware buffer, in mach_continuous_time ticks unless noted. 0 means the buffer
// never reached that stage. Fixed size and passed by value so the capture path never allocates.
typedef struct {
    uint64_t index;        // callback index within `generation`
    uint64_t generation;   // bumped every time the audio unit is (re)installed
    uint64_t seq;          // packet seq on the current connection, 0 when no computer is connected
    uint64_t host_time;    // AudioTimeStamp.mHostTime of the first frame (mach_absolute_time ticks)
    uint64_t entry;        // input callback entered
    uint64_t rendered;     // AudioUnitRender returned
    uint64_t send_start;   // just before send()
    uint64_t send_done;    // send() returned
    double sample_time;    // AudioTimeStamp.mSampleTime
    uint32_t frames;
    uint32_t bytes;        // packet bytes, header included
    uint32_t flags;        // CM_T_*
    uint32_t pad;
} cm_packet_times;

#define CM_T_SENT 1         // the whole packet went into the socket
#define CM_T_DROPPED 2      // a computer was connected but the packet was dropped (socket backed up)
#define CM_T_SPILLED 4      // part of the packet waits in the spill buffer for the next send
#define CM_T_RENDER_ERR 8   // AudioUnitRender failed
#define CM_T_HANDOFF 16     // sent by the sender thread, not the input callback
#define CM_T_DISCONT 32     // sample time jumped before this buffer

// SPSC ring; head and tail on separate cache lines so they never false-share. Drops on overflow.
typedef struct {
    uint64_t head;
    uint64_t pad0[7];
    uint64_t tail;
    uint64_t pad1[7];
    uint64_t mask;
    cm_packet_times *slots;
} cm_ring;

cm_ring *cm_ring_create(uint64_t capacity_pow2);

static inline bool cm_ring_push(cm_ring *r, const cm_packet_times *t) {
    uint64_t head = __atomic_load_n(&r->head, __ATOMIC_RELAXED);
    uint64_t tail = __atomic_load_n(&r->tail, __ATOMIC_ACQUIRE);
    if (head - tail > r->mask) return false;
    r->slots[head & r->mask] = *t;
    __atomic_store_n(&r->head, head + 1, __ATOMIC_RELEASE);
    return true;
}

static inline bool cm_ring_pop(cm_ring *r, cm_packet_times *out) {
    uint64_t tail = __atomic_load_n(&r->tail, __ATOMIC_RELAXED);
    uint64_t head = __atomic_load_n(&r->head, __ATOMIC_ACQUIRE);
    if (tail == head) return false;
    *out = r->slots[tail & r->mask];
    __atomic_store_n(&r->tail, tail + 1, __ATOMIC_RELEASE);
    return true;
}

// Single-producer single-consumer byte ring (recordings). Writes are all or nothing.
typedef struct {
    uint64_t head;
    uint64_t pad0[7];
    uint64_t tail;
    uint64_t pad1[7];
    uint64_t mask;
    uint8_t *bytes;
} cm_byte_ring;

cm_byte_ring *cm_byte_ring_create(uint64_t capacity_pow2);
bool cm_byte_ring_write(cm_byte_ring *r, const void *p, uint64_t n);
uint64_t cm_byte_ring_read(cm_byte_ring *r, void *out, uint64_t cap);
void cm_byte_ring_clear(cm_byte_ring *r);  // consumer side only

// Relaxed counters: written by the capture path and the transport thread, sampled by telemetry.
#define CM_C_CALLBACKS 0
#define CM_C_RENDER_ERR 1
#define CM_C_PACKETS_SENT 2
#define CM_C_BYTES_SENT 3
#define CM_C_DROPPED 4          // connected, but the socket was backed up: whole packet dropped
#define CM_C_SPILLS 5           // partial writes finished from the spill buffer
#define CM_C_UNSENT 6           // buffers captured while no computer was connected
#define CM_C_RING_OVERFLOW 7    // telemetry ring full
#define CM_C_AUDIO_CONNECTS 8
#define CM_C_AUDIO_REFUSED 9
#define CM_C_SIDE_CONNECTS 10
#define CM_C_SIDE_REFUSED 11
#define CM_C_SIDE_DROPPED 12
#define CM_C_PINGS 13
#define CM_C_PROTO_ERR 14
#define CM_C_OVERSIZE 15        // buffer larger than the packet buffer (never expected)
#define CM_C_REC_DROPPED 16     // recording bytes dropped (writer fell behind)
#define CM_C_HANDOFF_OVF 17     // handoff ring full
#define CM_C_INTERRUPTIONS 18
#define CM_C_ROUTE_CHANGES 19
#define CM_C_MAX_FRAMES 20      // largest buffer seen (frames)
#define CM_C_MIN_FRAMES 21      // smallest buffer seen (frames)
#define CM_C_SEND_ERR 22        // send() failed with an error other than EAGAIN
#define CM_C_DISCONT 23         // sample-time jumps seen by the callback
#define CM_C_OPUS_ERR 24        // Opus frames the encoder failed on (the PC conceals them)
#define CM_C_COUNT 32

uint64_t *cm_counters_create(void);

static inline void cm_counter_add(uint64_t *base, int32_t idx, uint64_t n) {
    __atomic_fetch_add(&base[idx], n, __ATOMIC_RELAXED);
}

static inline uint64_t cm_counter_load(const uint64_t *base, int32_t idx) {
    return __atomic_load_n(&base[idx], __ATOMIC_RELAXED);
}

#endif
