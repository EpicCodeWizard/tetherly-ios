#include "cf_wire.h"

_Static_assert(__BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__, "the wire format is little-endian and written with memcpy");

const uint8_t cf_start_code[4] = {0x00, 0x00, 0x00, 0x01};
const uint8_t cf_aud[6] = {0x00, 0x00, 0x00, 0x01, 0x09, 0x30};
const uint8_t cf_aud_hevc[7] = {0x00, 0x00, 0x00, 0x01, 0x46, 0x01, 0x50};
const uint8_t cf_sei_uuid[16] = {
    0xC4, 0x4E, 0x5F, 0x92, 0x7B, 0x3A, 0x4D, 0x1E, 0x9A, 0x6C, 0x2F, 0x81, 0xD5, 0xB7, 0xE3, 0x48,
};

static void header(uint8_t *out, size_t total, uint16_t type) {
    cf_put32(out, (uint32_t)(total - 4));
    cf_put16(out + 4, type);
    cf_put16(out + 6, 0);
}

static void stream_info(uint8_t *out, const cf_stream_info *info) {
    cf_put16(out + 8, CF_PROTOCOL_VERSION);
    cf_put16(out + 10, info->codec);
    cf_put16(out + 12, info->profile);
    cf_put16(out + 14, info->level);
    cf_put32(out + 16, info->width);
    cf_put32(out + 20, info->height);
    cf_put32(out + 24, info->fps_num);
    cf_put32(out + 28, info->fps_den);
    cf_put32(out + 32, info->slices_per_frame);
    out[36] = info->slices_progressive;
    out[37] = info->caps;
    out[38] = info->active_profile;
    out[39] = 0;
}

size_t cf_wire_hello(uint8_t *out, size_t cap, const cf_stream_info *info, const uint8_t *name, uint32_t name_len) {
    size_t total = CF_HELLO_FIXED_SIZE + (size_t)name_len;
    if (total > cap || total > CF_MAX_MESSAGE_SIZE) return 0;
    header(out, total, CF_MSG_HELLO);
    stream_info(out, info);
    cf_put32(out + 40, name_len);
    if (name_len) memcpy(out + 44, name, name_len);
    return total;
}

size_t cf_wire_format_change(uint8_t *out, const cf_stream_info *info) {
    header(out, CF_FORMAT_CHANGE_SIZE, CF_MSG_FORMAT_CHANGE);
    stream_info(out, info);
    return CF_FORMAT_CHANGE_SIZE;
}

size_t cf_wire_frame_timing(uint8_t *out, const cf_frame_timing *t) {
    header(out, CF_FRAME_TIMING_SIZE, CF_MSG_FRAME_TIMING);
    cf_put32(out + 8, t->frame_id);
    out[12] = t->is_idr;
    out[13] = t->slice_count;
    cf_put16(out + 14, 0);
    cf_put32(out + 16, t->frame_bytes);
    cf_put32(out + 20, 0);
    cf_put64(out + 24, t->capture_pts_us);
    cf_put64(out + 32, t->capture_callback_us);
    cf_put64(out + 40, t->encode_submit_us);
    cf_put64(out + 48, t->encode_output_us);
    cf_put64(out + 56, t->encode_complete_us);
    cf_put64(out + 64, t->first_byte_send_us);
    cf_put64(out + 72, t->last_byte_send_us);
    return CF_FRAME_TIMING_SIZE;
}

size_t cf_wire_clock_ping(uint8_t *out, uint32_t seq, uint64_t t1) {
    header(out, CF_CLOCK_PING_SIZE, CF_MSG_CLOCK_PING);
    cf_put32(out + 8, seq);
    cf_put32(out + 12, 0);
    cf_put64(out + 16, t1);
    return CF_CLOCK_PING_SIZE;
}

size_t cf_wire_clock_pong(uint8_t *out, uint32_t seq, uint64_t t1, uint64_t t2, uint64_t t3) {
    header(out, CF_CLOCK_PONG_SIZE, CF_MSG_CLOCK_PONG);
    cf_put32(out + 8, seq);
    cf_put32(out + 12, 0);
    cf_put64(out + 16, t1);
    cf_put64(out + 24, t2);
    cf_put64(out + 32, t3);
    return CF_CLOCK_PONG_SIZE;
}

size_t cf_wire_request_idr(uint8_t *out, uint32_t seq, uint32_t reason) {
    header(out, CF_REQUEST_IDR_SIZE, CF_MSG_REQUEST_IDR);
    cf_put32(out + 8, seq);
    cf_put32(out + 12, reason);
    return CF_REQUEST_IDR_SIZE;
}

size_t cf_wire_set_profile(uint8_t *out, uint32_t seq, uint32_t profile) {
    header(out, CF_SET_PROFILE_SIZE, CF_MSG_SET_PROFILE);
    cf_put32(out + 8, seq);
    cf_put32(out + 12, profile);
    return CF_SET_PROFILE_SIZE;
}

size_t cf_wire_stream_state(uint8_t *out, uint32_t state, uint32_t reason) {
    header(out, CF_STREAM_STATE_SIZE, CF_MSG_STREAM_STATE);
    cf_put32(out + 8, state);
    cf_put32(out + 12, reason);
    return CF_STREAM_STATE_SIZE;
}

int64_t cf_wire_frame(const uint8_t *buf, size_t len, uint16_t *type) {
    if (len < 4) return 0;
    uint32_t msg_len = cf_get32(buf);
    if (msg_len < 4 || (uint64_t)msg_len + 4 > CF_MAX_MESSAGE_SIZE) return -1;
    if (len < (size_t)msg_len + 4) return 0;
    *type = cf_get16(buf + 4);
    return (int64_t)msg_len + 4;
}

size_t cf_ep_escape(const uint8_t *in, size_t n, uint8_t *out) {
    size_t o = 0;
    int zeros = 0;
    for (size_t i = 0; i < n; i++) {
        if (zeros == 2 && in[i] <= 0x03) {
            out[o++] = 0x03;
            zeros = 0;
        }
        out[o++] = in[i];
        zeros = in[i] == 0 ? zeros + 1 : 0;
    }
    return o;
}

size_t cf_ep_unescape(const uint8_t *in, size_t n, uint8_t *out) {
    size_t o = 0;
    int zeros = 0;
    for (size_t i = 0; i < n; i++) {
        if (zeros == 2 && in[i] == 0x03) {
            zeros = 0;
            continue;
        }
        out[o++] = in[i];
        zeros = in[i] == 0 ? zeros + 1 : 0;
    }
    return o;
}

size_t cf_sei_frame_id(uint8_t *out, uint32_t frame_id) {
    // RBSP: payloadType 5, payloadSize 20, UUID, frameId LE, rbsp_trailing_bits.
    uint8_t rbsp[23];
    rbsp[0] = 0x05;
    rbsp[1] = 0x14;
    memcpy(rbsp + 2, cf_sei_uuid, 16);
    cf_put32(rbsp + 18, frame_id);
    rbsp[22] = 0x80;
    memcpy(out, cf_start_code, 4);
    out[4] = 0x06;
    return 5 + cf_ep_escape(rbsp, sizeof rbsp, out + 5);
}

size_t cf_sei_frame_id_hevc(uint8_t *out, uint32_t frame_id) {
    uint8_t rbsp[23];
    rbsp[0] = 0x05;
    rbsp[1] = 0x14;
    memcpy(rbsp + 2, cf_sei_uuid, 16);
    cf_put32(rbsp + 18, frame_id);
    rbsp[22] = 0x80;
    memcpy(out, cf_start_code, 4);
    out[4] = 39 << 1;  // PREFIX_SEI_NUT, layer 0
    out[5] = 0x01;     // temporal id 0
    return 6 + cf_ep_escape(rbsp, sizeof rbsp, out + 6);
}

int cf_avcc_scan_hevc(const uint8_t *p, size_t len, uint32_t prefix_len, cf_nal *out, int max, int *is_idr, int *slices) {
    size_t off = 0;
    int n = 0, idr = 0, sl = 0;
    while (off + prefix_len <= len) {
        uint32_t nal_len = 0;
        for (uint32_t i = 0; i < prefix_len; i++) nal_len = (nal_len << 8) | p[off + i];
        off += prefix_len;
        if (nal_len < 2 || nal_len > len - off || n >= max) return -1;
        uint8_t type = (p[off] >> 1) & 0x3F;
        if (type >= 19 && type <= 21) idr = 1;
        if (type < 32) sl++;
        out[n].offset = (uint32_t)off;
        out[n].length = nal_len;
        n++;
        off += nal_len;
    }
    if (off != len) return -1;
    *is_idr = idr;
    *slices = sl;
    return n;
}

int cf_avcc_scan(const uint8_t *p, size_t len, uint32_t prefix_len, cf_nal *out, int max, int *is_idr, int *slices) {
    size_t off = 0;
    int n = 0, idr = 0, sl = 0;
    while (off + prefix_len <= len) {
        uint32_t nal_len = 0;
        for (uint32_t i = 0; i < prefix_len; i++) nal_len = (nal_len << 8) | p[off + i];
        off += prefix_len;
        if (nal_len == 0 || nal_len > len - off || n >= max) return -1;
        uint8_t type = p[off] & 0x1F;
        if (type == 5) idr = 1;
        if (type == 1 || type == 5) sl++;
        out[n].offset = (uint32_t)off;
        out[n].length = nal_len;
        n++;
        off += nal_len;
    }
    if (off != len) return -1;
    *is_idr = idr;
    *slices = sl;
    return n;
}
