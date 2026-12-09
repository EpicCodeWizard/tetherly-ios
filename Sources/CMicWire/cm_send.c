#include "cm_send.h"

#include <errno.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/types.h>

static int would_block(void) { return errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR; }

static int flush(cm_spill *s, int fd, cm_send_events *ev) {
    while (s->off < s->len) {
        ssize_t w = send(fd, s->buf + s->off, s->len - s->off, MSG_DONTWAIT);
        if (w > 0) {
            s->off += (size_t)w;
            continue;
        }
        if (w < 0 && !would_block()) ev->send_errors++;
        return 0;
    }
    if (s->len) ev->flushed++;
    s->len = s->off = 0;
    return 1;
}

uint32_t cm_spill_send(cm_spill *s, int fd, const uint8_t *pkt, size_t len, size_t queue_limit, cm_send_events *ev) {
    if (s->len == 0 || flush(s, fd, ev)) {
        ssize_t w = send(fd, pkt, len, MSG_DONTWAIT);
        if (w == (ssize_t)len) return CM_SEND_SENT;
        if (w > 0 || (w < 0 && would_block())) {
            const size_t done = w > 0 ? (size_t)w : 0;
            if (done == 0) {
                // nothing of it went out: still on a packet boundary, so dropping it whole costs no framing
                if (queue_limit < len || len > s->cap) return CM_SEND_DROPPED;
            }
            memcpy(s->buf, pkt + done, len - done);
            s->len = len - done;
            s->off = 0;
            return CM_SEND_SPILLED;
        }
        ev->send_errors++;
        return CM_SEND_DROPPED;
    }
    if (s->len + len <= queue_limit && s->len + len <= s->cap) {
        memcpy(s->buf + s->len, pkt, len);
        s->len += len;
        return CM_SEND_SPILLED;
    }
    return CM_SEND_DROPPED;
}
