#ifndef CM_OPUS_H
#define CM_OPUS_H

// Opus for low class links (Bluetooth): mono, CELT only (RESTRICTED_LOWDELAY), CBR, no in-band
// FEC, no DTX. libopus is built from source (COpus), so the frame size and mode are ours to pick;
// Apple's AudioConverter Opus has neither 2.5/5 ms frames nor the low-delay mode.
//
// Real-time safe after cm_opus_create: init, push and encode never allocate, lock or make a
// syscall (libopus is built with USE_ALLOCA, so its scratch lives on the caller's stack).

#include <stddef.h>
#include <stdint.h>

typedef struct cm_opus cm_opus;

// Allocates and faults in everything (call off the audio thread).
cm_opus *cm_opus_create(void);

// True for the rates libopus encodes natively (8, 12, 16, 24, 48 kHz).
int cm_opus_rate_ok(uint32_t sample_rate);

// (Re)starts the encoder: `frame_48k` is 120 (2.5 ms) or 240 (5 ms), scaled to `sample_rate`.
// Returns 0, or a libopus error (< 0). Resets the buffered samples.
int cm_opus_init(cm_opus *o, uint32_t sample_rate, uint32_t frame_48k, uint32_t bitrate);

// Samples per frame at the encoder's rate (0 before a successful init).
uint32_t cm_opus_frame(const cm_opus *o);

// Appends one hardware buffer (interleaved, CM_FMT_*, any channel count), mixed down to mono.
// Samples that do not fit are dropped and counted (never expected: the buffer holds 4096 + a frame).
void cm_opus_push(cm_opus *o, const void *pcm, uint8_t sample_format, uint32_t channels, uint32_t frames);

// Encodes the next whole frame into `out`. Returns the packet length, 0 when less than a frame
// is buffered, or < 0 on an encoder error. `*lead` is how many samples before the first sample of
// the buffer last pushed the frame starts (negative: after it), for its capture time.
int32_t cm_opus_encode(cm_opus *o, uint8_t *out, uint32_t cap, int32_t *lead);

#endif
