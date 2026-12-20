#ifndef CF_WIRE_H
#define CF_WIRE_H

// Wire format shared by the encoder output path and the sideband. Pure C, host-tested on
// Linux; the receiver must agree byte for byte.

#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define CF_PROTOCOL_VERSION 1

enum {
    CF_MSG_HELLO = 1,
    CF_MSG_FRAME_TIMING = 2,
    CF_MSG_CLOCK_PING = 3,
    CF_MSG_CLOCK_PONG = 4,
    CF_MSG_REQUEST_IDR = 5,
    CF_MSG_FORMAT_CHANGE = 6,
    CF_MSG_SET_PROFILE = 7,
    CF_MSG_STREAM_STATE = 8,  // phone -> computer; older receivers skip it by length
};

#define CF_HEADER_SIZE 8
#define CF_HELLO_FIXED_SIZE 44
#define CF_FRAME_TIMING_SIZE 80
#define CF_CLOCK_PING_SIZE 24
#define CF_CLOCK_PONG_SIZE 40
#define CF_REQUEST_IDR_SIZE 16
#define CF_FORMAT_CHANGE_SIZE 40
#define CF_SET_PROFILE_SIZE 16
#define CF_STREAM_STATE_SIZE 16
#define CF_MAX_MESSAGE_SIZE 4096

// StreamState: u32 state, u32 reason. Sent after Hello only while not streaming, then on each change.
#define CF_STREAM_STATE_STREAMING 0
#define CF_STREAM_STATE_PAUSED 1
#define CF_PAUSE_REASON_NONE 0
#define CF_PAUSE_REASON_BACKGROUND 1  // app in the background without multitasking camera access

#define CF_CODEC_H264 1
#define CF_CODEC_HEVC 2
#define CF_PROFILE_CONSTRAINED_BASELINE 1
#define CF_PROFILE_CONSTRAINED_HIGH 2
#define CF_PROFILE_MAIN 3
#define CF_PROFILE_HIGH 4
#define CF_PROFILE_HEVC_MAIN 5

// Hello / FormatChange byte 37: what this app accepts. Byte 38: the profile now streaming.
#define CF_CAP_SET_PROFILE 0x01
#define CF_CAP_HEVC 0x02
#define CF_STREAM_PROFILE_STANDARD 0  // in SetProfile: "the phone's own setting"
#define CF_STREAM_PROFILE_LOW_LATENCY 1
#define CF_STREAM_PROFILE_LOW_LATENCY_HEVC 2
#define CF_STREAM_PROFILE_FORCE_STANDARD 3  // SetProfile only: standard whatever the phone's setting

#define CF_IDR_REASON_UNSPECIFIED 0
#define CF_IDR_REASON_DECODE_ERROR 1
#define CF_IDR_REASON_CLIENT_JOINED 2
#define CF_IDR_REASON_MANUAL 3

typedef struct {
    uint16_t codec;
    uint16_t profile;
    uint16_t level;  // level_idc, i.e. level x 10
    uint32_t width;
    uint32_t height;
    uint32_t fps_num;
    uint32_t fps_den;
    uint32_t slices_per_frame;
    uint8_t slices_progressive;
    uint8_t caps;            // CF_CAP_* (byte 37; 0 in apps before SetProfile existed)
    uint8_t active_profile;  // CF_STREAM_PROFILE_* (byte 38)
} cf_stream_info;

typedef struct {
    uint32_t frame_id;
    uint8_t is_idr;
    uint8_t slice_count;
    uint32_t frame_bytes;
    uint64_t capture_pts_us;
    uint64_t capture_callback_us;
    uint64_t encode_submit_us;
    uint64_t encode_output_us;
    uint64_t encode_complete_us;
    uint64_t first_byte_send_us;
    uint64_t last_byte_send_us;
} cf_frame_timing;

// little-endian; memcpy keeps these alignment-safe
static inline void cf_put16(uint8_t *p, uint16_t v) { memcpy(p, &v, 2); }
static inline void cf_put32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static inline void cf_put64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }
static inline uint16_t cf_get16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static inline uint32_t cf_get32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static inline uint64_t cf_get64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }

// Each writer returns the number of bytes written (0 if `cap` is too small for Hello).
size_t cf_wire_hello(uint8_t *out, size_t cap, const cf_stream_info *info, const uint8_t *name, uint32_t name_len);
size_t cf_wire_format_change(uint8_t *out, const cf_stream_info *info);
size_t cf_wire_frame_timing(uint8_t *out, const cf_frame_timing *t);
size_t cf_wire_clock_ping(uint8_t *out, uint32_t seq, uint64_t t1);
size_t cf_wire_clock_pong(uint8_t *out, uint32_t seq, uint64_t t1, uint64_t t2, uint64_t t3);
size_t cf_wire_request_idr(uint8_t *out, uint32_t seq, uint32_t reason);
size_t cf_wire_set_profile(uint8_t *out, uint32_t seq, uint32_t profile);
size_t cf_wire_stream_state(uint8_t *out, uint32_t state, uint32_t reason);

// Frames one inbound message. Returns its total size when complete, 0 when more bytes are
// needed, or -1 when the length field is impossible (the stream is then unrecoverable).
int64_t cf_wire_frame(const uint8_t *buf, size_t len, uint16_t *type);

// ---- H.264 Annex-B pieces ----

extern const uint8_t cf_start_code[4];
// AUD with primary_pic_type 1 (I and P: every slice type the encoder emits)
extern const uint8_t cf_aud[6];
extern const uint8_t cf_sei_uuid[16];

// 4 start code + 1 header + 22 payload + 1 trailing + 3 escapes; also covers the HEVC form
#define CF_SEI_MAX 32

extern const uint8_t cf_aud_hevc[7];

size_t cf_sei_frame_id(uint8_t *out, uint32_t frame_id);
size_t cf_sei_frame_id_hevc(uint8_t *out, uint32_t frame_id);

// Emulation prevention over an RBSP (bytes after the NAL header). `out` needs n + n/2 + 1 bytes.
size_t cf_ep_escape(const uint8_t *in, size_t n, uint8_t *out);
// Inverse; used by tests and as the receiver's reference.
size_t cf_ep_unescape(const uint8_t *in, size_t n, uint8_t *out);

typedef struct {
    uint32_t offset;  // of the NAL header byte
    uint32_t length;  // NAL bytes, header included
} cf_nal;

// AVCC NAL walk: count, or -1 if a length overruns or there are more than `max`.
// H.264: IDR = type 5, slices = types 1 and 5.
int cf_avcc_scan(const uint8_t *p, size_t len, uint32_t prefix_len, cf_nal *out, int max, int *is_idr, int *slices);
// HEVC: `is_idr` for IDR_W_RADL, IDR_N_LP and CRA (types 19 to 21); `slices` counts VCL NALs (0 to 31).
int cf_avcc_scan_hevc(const uint8_t *p, size_t len, uint32_t prefix_len, cf_nal *out, int max, int *is_idr, int *slices);

#endif
