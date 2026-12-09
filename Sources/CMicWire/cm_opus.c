#include "cm_opus.h"

#include <stdlib.h>
#include <string.h>

#include "cm_wire.h"
#include "opus.h"

// one hardware buffer (at most 4096 frames) plus a partly filled frame
#define FIFO_CAP 8192u

struct cm_opus {
    OpusEncoder *enc;
    uint32_t rate;
    uint32_t frame;
    float *fifo;
    uint32_t rd, len;   // unread samples are fifo[rd .. rd + len)
    int32_t pushed_at;  // where the last pushed buffer starts, relative to rd
};

cm_opus *cm_opus_create(void) {
    cm_opus *o = calloc(1, sizeof *o);
    if (!o) return NULL;
    const int size = opus_encoder_get_size(1);
    o->enc = size > 0 ? calloc(1, (size_t)size) : NULL;
    o->fifo = calloc(FIFO_CAP, sizeof(float));
    if (!o->enc || !o->fifo) {
        free(o->enc);
        free(o->fifo);
        free(o);
        return NULL;
    }
    return o;
}

int cm_opus_rate_ok(uint32_t r) { return r == 8000 || r == 12000 || r == 16000 || r == 24000 || r == 48000; }

int cm_opus_init(cm_opus *o, uint32_t sample_rate, uint32_t frame_48k, uint32_t bitrate) {
    o->frame = 0;
    o->rd = o->len = 0;
    o->pushed_at = 0;
    if (!cm_opus_rate_ok(sample_rate)) return OPUS_BAD_ARG;
    // RESTRICTED_LOWDELAY: CELT only, no SILK/hybrid lookahead; 2.5 ms of algorithmic delay
    int err = opus_encoder_init(o->enc, (opus_int32)sample_rate, 1, OPUS_APPLICATION_RESTRICTED_LOWDELAY);
    if (err != OPUS_OK) return err;
    if (bitrate < 6000) bitrate = 6000;
    if (bitrate > 128000) bitrate = 128000;
    opus_encoder_ctl(o->enc, OPUS_SET_BITRATE((opus_int32)bitrate));
    // CBR: a steady rate the link can plan for; no FEC (the link is reliable, FEC adds bits),
    // no DTX (silence frames keep the PC's concealment and clock estimate fed)
    opus_encoder_ctl(o->enc, OPUS_SET_VBR(0));
    opus_encoder_ctl(o->enc, OPUS_SET_INBAND_FEC(0));
    opus_encoder_ctl(o->enc, OPUS_SET_DTX(0));
    opus_encoder_ctl(o->enc, OPUS_SET_PACKET_LOSS_PERC(0));
    // bounds the time spent in the input callback; CELT at 48 kbit/s loses little below 10
    opus_encoder_ctl(o->enc, OPUS_SET_COMPLEXITY(5));
    o->rate = sample_rate;
    o->frame = (frame_48k <= 120 ? 120u : 240u) * sample_rate / 48000u;
    return OPUS_OK;
}

uint32_t cm_opus_frame(const cm_opus *o) { return o->frame; }

static float sample_at(const uint8_t *p, uint8_t fmt, size_t i) {
    switch (fmt) {
    case CM_FMT_F32: {
        float v;
        memcpy(&v, p + i * 4, 4);
        return v;
    }
    case CM_FMT_S16: {
        int16_t v;
        memcpy(&v, p + i * 2, 2);
        return (float)v * (1.0f / 32768.0f);
    }
    case CM_FMT_S24: {
        const uint8_t *b = p + i * 3;
        int32_t v = (int32_t)((uint32_t)b[0] << 8 | (uint32_t)b[1] << 16 | (uint32_t)b[2] << 24) >> 8;
        return (float)v * (1.0f / 8388608.0f);
    }
    case CM_FMT_S32: {
        int32_t v;
        memcpy(&v, p + i * 4, 4);
        return (float)((double)v * (1.0 / 2147483648.0));
    }
    default: return 0.0f;
    }
}

void cm_opus_push(cm_opus *o, const void *pcm, uint8_t fmt, uint32_t channels, uint32_t frames) {
    if (!o->frame || channels == 0) return;
    if (o->rd + o->len + frames > FIFO_CAP) {
        memmove(o->fifo, o->fifo + o->rd, (size_t)o->len * sizeof(float));
        o->rd = 0;
    }
    if (o->len + frames > FIFO_CAP) frames = FIFO_CAP - o->len;
    o->pushed_at = (int32_t)o->len;
    float *dst = o->fifo + o->rd + o->len;
    const uint8_t *src = pcm;
    const float scale = 1.0f / (float)channels;
    for (uint32_t f = 0; f < frames; f++) {
        float acc = 0.0f;
        for (uint32_t c = 0; c < channels; c++) acc += sample_at(src, fmt, (size_t)f * channels + c);
        dst[f] = channels == 1 ? acc : acc * scale;
    }
    o->len += frames;
}

int32_t cm_opus_encode(cm_opus *o, uint8_t *out, uint32_t cap, int32_t *lead) {
    if (!o->frame || o->len < o->frame) return 0;
    *lead = o->pushed_at;
    const opus_int32 n = opus_encode_float(o->enc, o->fifo + o->rd, (int)o->frame, out, (opus_int32)cap);
    o->rd += o->frame;
    o->len -= o->frame;
    o->pushed_at -= (int32_t)o->frame;
    if (o->len == 0) o->rd = 0;
    return n;
}
