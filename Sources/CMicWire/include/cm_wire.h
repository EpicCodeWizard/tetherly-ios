#ifndef CM_WIRE_H
#define CM_WIRE_H

// Wire format shared by the capture path and the sideband. Pure C, host-tested on Linux;
// the receiver must agree byte for byte.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <string.h>

#define CM_PROTOCOL_VERSION 1

// ---- Audio packets (the realtime "microphone" channel on the data link) ----

// "CMA1" in byte order: 43 4D 41 31.
#define CM_PACKET_MAGIC 0x31414D43u
#define CM_PACKET_HEADER_SIZE 64
#define CM_MAX_PAYLOAD (4096u * 8u * 4u)

enum {
    CM_FMT_S16 = 1,  // signed 16-bit little-endian
    CM_FMT_F32 = 2,  // IEEE float 32-bit little-endian, nominal range -1..1
    CM_FMT_S24 = 3,  // signed 24-bit little-endian, packed in 3 bytes
    CM_FMT_S32 = 4,  // signed 32-bit little-endian
};

#define CM_PKT_DISCONTINUITY 0x0001  // samples are missing before this packet
#define CM_PKT_FORMAT_CHANGED 0x0002 // first packet in a new format
#define CM_PKT_MUTED 0x0004          // the user muted the microphone; the payload is zeros

typedef struct {
    uint16_t flags;
    uint32_t payload_bytes;
    uint32_t seq;           // 1 on every new connection, +1 per packet
    uint32_t frames;        // sample frames in the payload
    uint32_t sample_rate;
    uint8_t channels;
    uint8_t sample_format;  // CM_FMT_*
    uint64_t sample_time;   // AudioTimeStamp.mSampleTime of the first frame
    uint64_t capture_us;    // host time of the first frame, phone continuous clock (us)
    uint64_t callback_us;   // input callback entered (us)
    uint64_t send_us;       // just before the write of this packet (us)
} cm_packet;

static inline uint32_t cm_sample_bytes(uint8_t fmt) {
    switch (fmt) {
    case CM_FMT_S16: return 2;
    case CM_FMT_F32: return 4;
    case CM_FMT_S24: return 3;
    case CM_FMT_S32: return 4;
    default: return 0;
    }
}

size_t cm_wire_packet_header(uint8_t *out, const cm_packet *p);

// Opus packets, only after the PC asked for Opus (CM_MSG_CODEC_REQUEST): "CMO1" in byte order,
// then flags u16, payload bytes u16, seq u32, the low 32 bits of capture_us. 16 bytes instead of 64
// because Bluetooth carries ~100-200 kbit/s and a 5 ms frame is ~30 bytes of audio.
#define CM_OPUS_MAGIC 0x314F4D43u
#define CM_OPUS_HEADER_SIZE 16
#define CM_OPUS_MAX_PAYLOAD 1275u

size_t cm_wire_opus_header(uint8_t *out, uint16_t flags, uint16_t payload_bytes, uint32_t seq, uint64_t capture_us);

// Patches send_us into an already written header (stamped as late as possible).
void cm_wire_patch_send_us(uint8_t *header, uint64_t send_us);

// Parses a header. Returns the total packet size (header + payload) when the header is valid,
// 0 when fewer than 64 bytes are available, -1 when the header is invalid (bad magic, header
// size, format, or a payload size that does not match frames x channels x sample size).
int64_t cm_wire_parse_packet(const uint8_t *buf, size_t len, cm_packet *out);

// ---- Sideband (the interactive "microphone" channel on the data link) ----

enum {
    CM_MSG_HELLO = 1,
    CM_MSG_FORMAT_CHANGE = 2,
    CM_MSG_CLOCK_PING = 3,
    CM_MSG_CLOCK_PONG = 4,
    CM_MSG_STATS = 5,
    CM_MSG_CODEC_REQUEST = 6,  // PC to phone; phones that predate it skip it by its length
};

#define CM_CODEC_PCM 0
#define CM_CODEC_OPUS 1
#define CM_CAPS_OPUS 0x0001  // the PC decodes Opus

#define CM_HEADER_SIZE 8
#define CM_HELLO_FIXED_SIZE 40
#define CM_FORMAT_CHANGE_SIZE 32
#define CM_CLOCK_PING_SIZE 24
#define CM_CLOCK_PONG_SIZE 40
#define CM_STATS_SIZE 48
#define CM_CODEC_REQUEST_SIZE 20
#define CM_MAX_MESSAGE_SIZE 4096

#define CM_INFO_VOICE_PROCESSING 0x0001
#define CM_INFO_MUTED 0x0002

typedef struct {
    uint16_t sample_format;
    uint32_t sample_rate;
    uint16_t channels;
    uint16_t flags;            // CM_INFO_*
    uint32_t io_buffer_frames; // frames per hardware buffer the session granted
    uint32_t input_latency_us; // AVAudioSession.inputLatency
    uint16_t codec;            // CM_CODEC_*: bytes 28..29, zero (PCM) for receivers that predate it
    uint16_t codec_frames;     // samples per Opus frame at sample_rate (bytes 30..31)
} cm_stream_info;

typedef struct {
    uint16_t caps;       // CM_CAPS_*
    uint16_t want;       // CM_CODEC_* the PC's channel class calls for
    uint32_t bitrate;    // bit/s, 0 = the phone's default
    uint16_t frame_48k;  // samples per Opus frame at 48 kHz (120 or 240), 0 = default
} cm_codec_request;

typedef struct {
    uint64_t packets_captured;
    uint64_t packets_sent;
    uint64_t packets_dropped;
    uint64_t render_errors;
    uint32_t interruptions;
    uint32_t route_changes;
} cm_stats;

// Both ends are little-endian; memcpy keeps these alignment-safe.
static inline void cm_put16(uint8_t *p, uint16_t v) { memcpy(p, &v, 2); }
static inline void cm_put32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static inline void cm_put64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }
static inline uint16_t cm_get16(const uint8_t *p) { uint16_t v; memcpy(&v, p, 2); return v; }
static inline uint32_t cm_get32(const uint8_t *p) { uint32_t v; memcpy(&v, p, 4); return v; }
static inline uint64_t cm_get64(const uint8_t *p) { uint64_t v; memcpy(&v, p, 8); return v; }

// Each writer returns the number of bytes written (0 if `cap` is too small for Hello).
size_t cm_wire_hello(uint8_t *out, size_t cap, const cm_stream_info *info, const uint8_t *device, uint32_t device_len,
                     const uint8_t *input, uint32_t input_len);
size_t cm_wire_format_change(uint8_t *out, const cm_stream_info *info);
size_t cm_wire_clock_ping(uint8_t *out, uint32_t seq, uint64_t t1);
size_t cm_wire_clock_pong(uint8_t *out, uint32_t seq, uint64_t t1, uint64_t t2, uint64_t t3);
size_t cm_wire_stats(uint8_t *out, const cm_stats *s);

// Reads the stream description from a Hello or FormatChange (bytes 8..31).
void cm_wire_read_info(const uint8_t *msg, cm_stream_info *out);

// Reads a CodecRequest of `len` bytes; false if it is too short.
bool cm_wire_read_codec_request(const uint8_t *msg, size_t len, cm_codec_request *out);
size_t cm_wire_codec_request(uint8_t *out, const cm_codec_request *r);

// Frames one inbound sideband message. Returns its total size when complete, 0 when more bytes
// are needed, or -1 when the length field is impossible (the stream is then unrecoverable).
int64_t cm_wire_frame(const uint8_t *buf, size_t len, uint16_t *type);

#endif
