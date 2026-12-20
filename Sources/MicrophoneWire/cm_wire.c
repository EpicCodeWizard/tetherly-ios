#include "cm_wire.h"

_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "the wire format is little-endian and written with memcpy");

size_t cm_wire_packet_header(uint8_t *out, const cm_packet *p) {
    cm_put32(out, CM_PACKET_MAGIC);
    cm_put16(out + 4, CM_PACKET_HEADER_SIZE);
    cm_put16(out + 6, p->flags);
    cm_put32(out + 8, p->payload_bytes);
    cm_put32(out + 12, p->seq);
    cm_put32(out + 16, p->frames);
    cm_put32(out + 20, p->sample_rate);
    out[24] = p->channels;
    out[25] = p->sample_format;
    cm_put16(out + 26, 0);
    cm_put32(out + 28, 0);
    cm_put64(out + 32, p->sample_time);
    cm_put64(out + 40, p->capture_us);
    cm_put64(out + 48, p->callback_us);
    cm_put64(out + 56, p->send_us);
    return CM_PACKET_HEADER_SIZE;
}

void cm_wire_patch_send_us(uint8_t *header, uint64_t send_us) { cm_put64(header + 56, send_us); }

size_t cm_wire_opus_header(uint8_t *out, uint16_t flags, uint16_t payload_bytes, uint32_t seq, uint64_t capture_us) {
    cm_put32(out, CM_OPUS_MAGIC);
    cm_put16(out + 4, flags);
    cm_put16(out + 6, payload_bytes);
    cm_put32(out + 8, seq);
    cm_put32(out + 12, (uint32_t)capture_us);
    return CM_OPUS_HEADER_SIZE;
}

int64_t cm_wire_parse_packet(const uint8_t *buf, size_t len, cm_packet *out) {
    if (len < CM_PACKET_HEADER_SIZE) return 0;
    if (cm_get32(buf) != CM_PACKET_MAGIC || cm_get16(buf + 4) != CM_PACKET_HEADER_SIZE) return -1;
    cm_packet p;
    p.flags = cm_get16(buf + 6);
    p.payload_bytes = cm_get32(buf + 8);
    p.seq = cm_get32(buf + 12);
    p.frames = cm_get32(buf + 16);
    p.sample_rate = cm_get32(buf + 20);
    p.channels = buf[24];
    p.sample_format = buf[25];
    p.sample_time = cm_get64(buf + 32);
    p.capture_us = cm_get64(buf + 40);
    p.callback_us = cm_get64(buf + 48);
    p.send_us = cm_get64(buf + 56);
    const uint32_t bytes = cm_sample_bytes(p.sample_format);
    if (!bytes || p.channels == 0 || p.channels > 8 || p.sample_rate == 0 || p.frames > 4096) return -1;
    if (p.payload_bytes > CM_MAX_PAYLOAD || p.payload_bytes != p.frames * p.channels * bytes) return -1;
    if (out) *out = p;
    return (int64_t)CM_PACKET_HEADER_SIZE + p.payload_bytes;
}

static void header(uint8_t *out, size_t total, uint16_t type) {
    cm_put32(out, (uint32_t)(total - 4));
    cm_put16(out + 4, type);
    cm_put16(out + 6, 0);
}

static void stream_info(uint8_t *out, const cm_stream_info *info) {
    cm_put16(out + 8, CM_PROTOCOL_VERSION);
    cm_put16(out + 10, info->sample_format);
    cm_put32(out + 12, info->sample_rate);
    cm_put16(out + 16, info->channels);
    cm_put16(out + 18, info->flags);
    cm_put32(out + 20, info->io_buffer_frames);
    cm_put32(out + 24, info->input_latency_us);
    cm_put16(out + 28, info->codec);
    cm_put16(out + 30, info->codec_frames);
}

void cm_wire_read_info(const uint8_t *m, cm_stream_info *out) {
    out->sample_format = cm_get16(m + 10);
    out->sample_rate = cm_get32(m + 12);
    out->channels = cm_get16(m + 16);
    out->flags = cm_get16(m + 18);
    out->io_buffer_frames = cm_get32(m + 20);
    out->input_latency_us = cm_get32(m + 24);
    out->codec = cm_get16(m + 28);
    out->codec_frames = cm_get16(m + 30);
}

bool cm_wire_read_codec_request(const uint8_t *m, size_t len, cm_codec_request *out) {
    if (len < CM_CODEC_REQUEST_SIZE) return false;
    out->caps = cm_get16(m + 8);
    out->want = cm_get16(m + 10);
    out->bitrate = cm_get32(m + 12);
    out->frame_48k = cm_get16(m + 16);
    return true;
}

size_t cm_wire_codec_request(uint8_t *out, const cm_codec_request *r) {
    header(out, CM_CODEC_REQUEST_SIZE, CM_MSG_CODEC_REQUEST);
    cm_put16(out + 8, r->caps);
    cm_put16(out + 10, r->want);
    cm_put32(out + 12, r->bitrate);
    cm_put16(out + 16, r->frame_48k);
    cm_put16(out + 18, 0);
    return CM_CODEC_REQUEST_SIZE;
}

size_t cm_wire_hello(uint8_t *out, size_t cap, const cm_stream_info *info, const uint8_t *device, uint32_t device_len,
                     const uint8_t *input, uint32_t input_len) {
    const size_t total = CM_HELLO_FIXED_SIZE + (size_t)device_len + (size_t)input_len;
    if (total > cap || total > CM_MAX_MESSAGE_SIZE) return 0;
    header(out, total, CM_MSG_HELLO);
    stream_info(out, info);
    cm_put32(out + 32, device_len);
    cm_put32(out + 36, input_len);
    if (device_len) memcpy(out + 40, device, device_len);
    if (input_len) memcpy(out + 40 + device_len, input, input_len);
    return total;
}

size_t cm_wire_format_change(uint8_t *out, const cm_stream_info *info) {
    header(out, CM_FORMAT_CHANGE_SIZE, CM_MSG_FORMAT_CHANGE);
    stream_info(out, info);
    return CM_FORMAT_CHANGE_SIZE;
}

size_t cm_wire_clock_ping(uint8_t *out, uint32_t seq, uint64_t t1) {
    header(out, CM_CLOCK_PING_SIZE, CM_MSG_CLOCK_PING);
    cm_put32(out + 8, seq);
    cm_put32(out + 12, 0);
    cm_put64(out + 16, t1);
    return CM_CLOCK_PING_SIZE;
}

size_t cm_wire_clock_pong(uint8_t *out, uint32_t seq, uint64_t t1, uint64_t t2, uint64_t t3) {
    header(out, CM_CLOCK_PONG_SIZE, CM_MSG_CLOCK_PONG);
    cm_put32(out + 8, seq);
    cm_put32(out + 12, 0);
    cm_put64(out + 16, t1);
    cm_put64(out + 24, t2);
    cm_put64(out + 32, t3);
    return CM_CLOCK_PONG_SIZE;
}

size_t cm_wire_stats(uint8_t *out, const cm_stats *s) {
    header(out, CM_STATS_SIZE, CM_MSG_STATS);
    cm_put64(out + 8, s->packets_captured);
    cm_put64(out + 16, s->packets_sent);
    cm_put64(out + 24, s->packets_dropped);
    cm_put64(out + 32, s->render_errors);
    cm_put32(out + 40, s->interruptions);
    cm_put32(out + 44, s->route_changes);
    return CM_STATS_SIZE;
}

int64_t cm_wire_frame(const uint8_t *buf, size_t len, uint16_t *type) {
    if (len < 4) return 0;
    const uint32_t msg_len = cm_get32(buf);
    if (msg_len < 4 || (uint64_t)msg_len + 4 > CM_MAX_MESSAGE_SIZE) return -1;
    if (len < (size_t)msg_len + 4) return 0;
    *type = cm_get16(buf + 4);
    return (int64_t)msg_len + 4;
}
