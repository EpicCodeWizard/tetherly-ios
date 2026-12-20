#ifndef CM_SEND_H
#define CM_SEND_H

// The audio socket's write policy in plain POSIX (host-tested on a socketpair). No allocation,
// no locks, only non-blocking send().

#include <stddef.h>
#include <stdint.h>

// Outcomes (equal to CM_T_SENT, CM_T_DROPPED and CM_T_SPILLED in cm_rt.h).
#define CM_SEND_SENT 1u
#define CM_SEND_DROPPED 2u
#define CM_SEND_SPILLED 4u

typedef struct {
    uint8_t *buf;  // preallocated by the owner
    size_t cap;    // at least one whole packet
    size_t len;
    size_t off;
} cm_spill;

typedef struct {
    uint32_t send_errors;  // send() failures other than EAGAIN/EINTR
    uint32_t flushed;      // spills emptied completely
} cm_send_events;

// Writes one whole packet to a non-blocking stream socket without ever blocking.
// - A partial write leaves the rest in the spill, so the byte stream never loses its framing.
// - While a spill cannot be flushed, the packet is appended behind it only if the spill then holds
//   at most `queue_limit` bytes; otherwise it is dropped whole. With queue_limit 0 nothing but the
//   rest of one packet ever waits, so a socket that stops taking data costs dropped packets, not
//   delay: the packet sent once it drains is the newest one.
uint32_t cm_spill_send(cm_spill *s, int fd, const uint8_t *pkt, size_t len, size_t queue_limit, cm_send_events *ev);

// Forgets anything waiting (a new connection must not receive the old one's bytes).
static inline void cm_spill_reset(cm_spill *s) { s->len = s->off = 0; }

#endif
