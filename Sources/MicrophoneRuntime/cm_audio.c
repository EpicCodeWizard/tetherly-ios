#include "cm_audio.h"
#include "cm_send.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/semaphore.h>
#include <mach/thread_policy.h>
#include <math.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/workgroup.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>
#include <sys/qos.h>
#include <sys/socket.h>
#include <unistd.h>

#define PACKET_BYTES (CM_PACKET_HEADER_SIZE + CM_MAX_PAYLOAD)
#define SPILL_BYTES (512u << 10)
#define HANDOFF_SLOTS 16
#define NAME_MAX_BYTES 1024
#define TX_BYTES 65536
#define RX_BYTES CM_MAX_MESSAGE_SIZE
#define RECORDER_BYTES (8u << 20)

#define CL _Alignas(64)

// The send path state: owned by exactly one thread at a time (the input callback in direct mode,
// the sender thread in handoff mode). The mode only changes while the unit is stopped.
typedef struct {
    cm_spill spill;
    uint32_t conn_gen_seen;
} send_state;

_Static_assert(CM_SEND_SENT == CM_T_SENT && CM_SEND_DROPPED == CM_T_DROPPED && CM_SEND_SPILLED == CM_T_SPILLED,
               "cm_send outcomes double as telemetry flags");

struct cm_audio {
    // Input callback (the audio unit's real-time thread).
    CL AudioUnit unit;  // atomic
    cm_format fmt;
    uint32_t bytes_per_frame;
    int send_mode;
    uint64_t generation;  // atomic
    uint64_t gen_seen;
    uint64_t index;
    double next_sample_time;
    int have_sample_time;
    uint32_t seq;
    uint16_t pending_flags;
    uint32_t io_conn_gen;
    AudioBufferList abl;
    uint8_t *pkt;
    send_state io_send;
    cm_ring *io_ring;
    uint64_t *counters;
    cm_byte_ring *rec_ring;
    uint32_t recording;   // atomic
    uint32_t muted;       // atomic
    uint32_t peak_bits[2];  // atomic, float bits
    // Opus (low class links): encoded inline here. libopus with USE_ALLOCA never allocates, locks
    // or makes a syscall, and a 5 ms CELT mono frame at complexity 5 costs tens of microseconds,
    // so no encoder thread (and no extra hop) is needed.
    cm_opus *opus;
    uint32_t opus_on;
    uint32_t opus_key;   // codec_gen the encoder was set up for
    uint64_t opus_gen;   // unit generation it was set up for
    uint32_t opus_conn;  // conn_gen it was set up for

    // Handoff: input callback -> sender thread.
    CL uint64_t ho_head;
    CL uint64_t ho_tail;
    uint8_t *ho_slots;
    uint32_t ho_len[HANDOFF_SLOTS];
    cm_packet_times ho_times[HANDOFF_SLOTS];
    semaphore_t ho_sem;
    cm_ring *sender_ring;
    send_state ho_send;
    int sender_started;
    uint32_t sender_period_us, sender_computation_us, sender_constraint_us;
    uint32_t sender_join;
    uint32_t sender_request;  // atomic: re-apply policy / workgroup
    os_workgroup_t workgroup;  // set on install (handoff mode)
    int32_t sender_policy_result;  // atomic
    int32_t sender_wg_result;      // atomic

    // Shared, atomics only.
    CL int audio_fd;
    CL uint32_t audio_busy;
    CL uint32_t conn_gen;
    uint32_t side_up;
    uint32_t queue_limit;  // atomic: bytes of whole packets the spill may hold behind a blocked socket
    uint32_t link_low;       // atomic: the data link runs the channels on a low class transport
    uint32_t codec_gen;      // atomic: bumped by the transport thread when the codec settings change
    uint32_t codec_want;     // atomic CM_CODEC_*
    uint32_t codec_frame48;  // atomic: Opus frame in samples at 48 kHz
    uint32_t codec_bitrate;  // atomic: Opus bit/s

    // Transport thread.
    CL int pending_audio;  // atomic: an adopted connection the transport thread has not taken yet
    int pending_side;      // atomic
    uint32_t transport_qos;
    int side_fd;
    int wake_rd, wake_wr;  // self-pipe: settings, format and adopted connections wake the transport at once
    size_t rx_len;
    size_t tx_len;
    uint8_t rx[RX_BYTES];
    uint8_t tx[TX_BYTES];
    uint64_t numer, denom;
    uint64_t last_stats_us;
    cm_codec_request pc_req;  // the current sideband's CodecRequest
    int have_pc_req;

    // Socket options and stream description, guarded by info_lock (never taken on the audio path).
    pthread_mutex_t info_lock;
    cm_sock_opts opts;
    int32_t opt_results[4];
    uint32_t opts_dirty;  // atomic
    cm_stream_info info;
    uint8_t device[NAME_MAX_BYTES];
    uint32_t device_len;
    uint8_t input[NAME_MAX_BYTES];
    uint32_t input_len;
    uint64_t format_seq;
    uint64_t format_seq_sent;
};

static inline uint64_t ticks_to_us(const cm_audio *a, uint64_t t) { return t * a->numer / a->denom / 1000ull; }
static uint64_t now_us(const cm_audio *a) { return ticks_to_us(a, mach_continuous_time()); }

cm_audio *cm_audio_create(void) {
    cm_audio *a = NULL;
    if (posix_memalign((void **)&a, 64, sizeof(cm_audio)) != 0) return NULL;
    memset(a, 0, sizeof(*a));
    a->counters = cm_counters_create();
    a->io_ring = cm_ring_create(4096);
    a->sender_ring = cm_ring_create(4096);
    a->rec_ring = cm_byte_ring_create(RECORDER_BYTES);
    // Every buffer the audio thread touches is allocated and faulted in here, never later.
    posix_memalign((void **)&a->pkt, 64, PACKET_BYTES);
    memset(a->pkt, 0, PACKET_BYTES);
    posix_memalign((void **)&a->io_send.spill.buf, 64, SPILL_BYTES);
    memset(a->io_send.spill.buf, 0, SPILL_BYTES);
    a->io_send.spill.cap = SPILL_BYTES;
    posix_memalign((void **)&a->ho_send.spill.buf, 64, SPILL_BYTES);
    memset(a->ho_send.spill.buf, 0, SPILL_BYTES);
    a->ho_send.spill.cap = SPILL_BYTES;
    posix_memalign((void **)&a->ho_slots, 64, (size_t)HANDOFF_SLOTS * PACKET_BYTES);
    memset(a->ho_slots, 0, (size_t)HANDOFF_SLOTS * PACKET_BYTES);
    a->opus = cm_opus_create();
    a->codec_frame48 = 240;
    a->codec_bitrate = 48000;
    semaphore_create(mach_task_self(), &a->ho_sem, SYNC_POLICY_FIFO, 0);
    a->audio_fd = -1;
    a->side_fd = -1;
    a->pending_audio = -1;
    a->pending_side = -1;
    a->wake_rd = a->wake_wr = -1;
    int wp[2];
    if (pipe(wp) == 0) {
        for (int i = 0; i < 2; i++) {
            fcntl(wp[i], F_SETFL, fcntl(wp[i], F_GETFL) | O_NONBLOCK);
            fcntl(wp[i], F_SETFD, FD_CLOEXEC);
        }
        a->wake_rd = wp[0];
        a->wake_wr = wp[1];
    }
    a->counters[CM_C_MIN_FRAMES] = UINT64_MAX;
    a->opts = (cm_sock_opts){.nodelay = 1, .sndbuf = 131072, .notsent_lowat = -1, .service_type = -1, .stats = 1, .queue_bytes = 0};
    for (int i = 0; i < 4; i++) a->opt_results[i] = -1;
    a->transport_qos = QOS_CLASS_USER_INTERACTIVE;
    a->sender_policy_result = -1;
    a->sender_wg_result = -1;
    a->sender_join = 1;
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    a->numer = tb.numer;
    a->denom = tb.denom;
    pthread_mutex_init(&a->info_lock, NULL);
    return a;
}

uint64_t *cm_audio_counters(cm_audio *a) { return a->counters; }
cm_ring *cm_audio_io_ring(cm_audio *a) { return a->io_ring; }
cm_ring *cm_audio_sender_ring(cm_audio *a) { return a->sender_ring; }
cm_byte_ring *cm_audio_recorder_ring(cm_audio *a) { return a->rec_ring; }
uint64_t cm_audio_generation(cm_audio *a) { return __atomic_load_n(&a->generation, __ATOMIC_ACQUIRE); }

void cm_audio_set_muted(cm_audio *a, bool muted) { __atomic_store_n(&a->muted, muted ? 1 : 0, __ATOMIC_RELAXED); }
void cm_audio_set_recording(cm_audio *a, bool on) { __atomic_store_n(&a->recording, on ? 1 : 0, __ATOMIC_RELEASE); }

void cm_audio_take_peaks(cm_audio *a, float out[2]) {
    for (int c = 0; c < 2; c++) {
        uint32_t bits = __atomic_exchange_n(&a->peak_bits[c], 0, __ATOMIC_RELAXED);
        memcpy(&out[c], &bits, 4);
    }
}

void cm_audio_set_sender_policy(cm_audio *a, uint32_t period_us, uint32_t computation_us, uint32_t constraint_us,
                                bool join_workgroup) {
    a->sender_period_us = period_us;
    a->sender_computation_us = computation_us;
    a->sender_constraint_us = constraint_us;
    a->sender_join = join_workgroup ? 1 : 0;
}

void cm_audio_sender_status(cm_audio *a, int32_t *policy, int32_t *workgroup) {
    *policy = __atomic_load_n(&a->sender_policy_result, __ATOMIC_RELAXED);
    *workgroup = __atomic_load_n(&a->sender_wg_result, __ATOMIC_RELAXED);
}


static void counter_min_max(cm_audio *a, uint32_t frames) {
    if (frames > a->counters[CM_C_MAX_FRAMES]) __atomic_store_n(&a->counters[CM_C_MAX_FRAMES], frames, __ATOMIC_RELAXED);
    if (frames < a->counters[CM_C_MIN_FRAMES]) __atomic_store_n(&a->counters[CM_C_MIN_FRAMES], frames, __ATOMIC_RELAXED);
}

// one whole packet without blocking (policy in cm_send.c); returns the CM_T_* outcome
static uint32_t send_packet(cm_audio *a, send_state *s, uint8_t *pkt, size_t len, cm_packet_times *t) {
    __atomic_store_n(&a->audio_busy, 1, __ATOMIC_SEQ_CST);
    const int fd = __atomic_load_n(&a->audio_fd, __ATOMIC_SEQ_CST);
    if (fd < 0) {
        cm_counter_add(a->counters, CM_C_UNSENT, 1);
        __atomic_store_n(&a->audio_busy, 0, __ATOMIC_RELEASE);
        return 0;
    }
    t->send_start = mach_continuous_time();
    // the compact Opus header has no send time
    if (cm_get32(pkt) == CM_PACKET_MAGIC) cm_wire_patch_send_us(pkt, ticks_to_us(a, t->send_start));
    cm_send_events ev = {0};
    const uint32_t outcome = cm_spill_send(&s->spill, fd, pkt, len, __atomic_load_n(&a->queue_limit, __ATOMIC_RELAXED), &ev);
    t->send_done = mach_continuous_time();
    __atomic_store_n(&a->audio_busy, 0, __ATOMIC_RELEASE);
    if (ev.send_errors) cm_counter_add(a->counters, CM_C_SEND_ERR, ev.send_errors);
    if (ev.flushed) cm_counter_add(a->counters, CM_C_SPILLS, ev.flushed);
    if (outcome == CM_T_DROPPED) {
        cm_counter_add(a->counters, CM_C_DROPPED, 1);
    } else {
        cm_counter_add(a->counters, CM_C_PACKETS_SENT, 1);
        cm_counter_add(a->counters, CM_C_BYTES_SENT, len);
    }
    return outcome;
}


static float sample_peak(const uint8_t *p, uint32_t frames, uint32_t channels, uint8_t fmt, int ch) {
    float peak = 0;
    if ((uint32_t)ch >= channels) return 0;
    switch (fmt) {
    case CM_FMT_F32: {
        const float *s = (const float *)p;
        for (uint32_t i = 0; i < frames; i++) {
            float v = fabsf(s[i * channels + (uint32_t)ch]);
            if (v > peak) peak = v;
        }
        break;
    }
    case CM_FMT_S16: {
        const int16_t *s = (const int16_t *)p;
        int32_t m = 0;
        for (uint32_t i = 0; i < frames; i++) {
            int32_t v = s[i * channels + (uint32_t)ch];
            if (v < 0) v = -v;
            if (v > m) m = v;
        }
        peak = (float)m / 32768.0f;
        break;
    }
    case CM_FMT_S24: {
        int32_t m = 0;
        for (uint32_t i = 0; i < frames; i++) {
            const uint8_t *b = p + ((size_t)i * channels + (uint32_t)ch) * 3;
            int32_t v = (int32_t)((uint32_t)b[0] << 8 | (uint32_t)b[1] << 16 | (uint32_t)b[2] << 24) >> 8;
            if (v < 0) v = -v;
            if (v > m) m = v;
        }
        peak = (float)m / 8388608.0f;
        break;
    }
    case CM_FMT_S32: {
        const int32_t *s = (const int32_t *)p;
        int64_t m = 0;
        for (uint32_t i = 0; i < frames; i++) {
            int64_t v = s[i * channels + (uint32_t)ch];
            if (v < 0) v = -v;
            if (v > m) m = v;
        }
        peak = (float)((double)m / 2147483648.0);
        break;
    }
    }
    return peak;
}

static void update_peak(cm_audio *a, int ch, float v) {
    uint32_t old_bits = __atomic_load_n(&a->peak_bits[ch], __ATOMIC_RELAXED);
    float old;
    memcpy(&old, &old_bits, 4);
    if (v > old) {
        uint32_t bits;
        memcpy(&bits, &v, 4);
        __atomic_store_n(&a->peak_bits[ch], bits, __ATOMIC_RELAXED);
    }
}

// The input callback's Opus path: the buffer joins the encoder's FIFO and every whole frame goes
// out at once as its own packet (seq +1 each, so the PC conceals exactly the frames it misses).
static OSStatus send_opus(cm_audio *a, const AudioTimeStamp *ts, uint32_t frames, const uint8_t *payload,
                          uint16_t muted_flag, bool connected, uint32_t cg, cm_packet_times *t) {
    cm_opus_push(a->opus, payload, a->fmt.sample_format, a->fmt.channels, frames);
    const uint64_t cont = mach_continuous_time(), abs_now = mach_absolute_time();
    const uint64_t cap_us = ts->mHostTime ? ticks_to_us(a, ts->mHostTime + (cont - abs_now)) : 0;
    uint32_t bytes = 0;
    int32_t lead = 0, n;
    while ((n = cm_opus_encode(a->opus, a->pkt + CM_OPUS_HEADER_SIZE, CM_OPUS_MAX_PAYLOAD, &lead)) != 0) {
        if (n < 0) {
            cm_counter_add(a->counters, CM_C_OPUS_ERR, 1);
            continue;
        }
        // the frame's first sample is `lead` samples before this buffer's first one
        const int64_t off_us = (int64_t)lead * 1000000 / (int64_t)a->fmt.sample_rate;
        const uint64_t fcap = cap_us ? (uint64_t)((int64_t)cap_us - off_us) : 0;
        const uint32_t seq = connected ? ++a->seq : 0;
        const uint32_t len = CM_OPUS_HEADER_SIZE + (uint32_t)n;
        cm_wire_opus_header(a->pkt, (uint16_t)(a->pending_flags | muted_flag), (uint16_t)n, seq, fcap);
        t->seq = seq;
        bytes += len;
        if (!connected) {
            cm_counter_add(a->counters, CM_C_UNSENT, 1);
            continue;
        }
        a->pending_flags = 0;
        if (a->send_mode == CM_SEND_HANDOFF) {
            const uint64_t head = __atomic_load_n(&a->ho_head, __ATOMIC_RELAXED);
            const uint64_t tail = __atomic_load_n(&a->ho_tail, __ATOMIC_ACQUIRE);
            if (head - tail >= HANDOFF_SLOTS) {
                cm_counter_add(a->counters, CM_C_HANDOFF_OVF, 1);
                a->pending_flags |= CM_PKT_DISCONTINUITY;
                continue;
            }
            const uint32_t slot = (uint32_t)(head % HANDOFF_SLOTS);
            memcpy(a->ho_slots + (size_t)slot * PACKET_BYTES, a->pkt, len);
            a->ho_len[slot] = len;
            cm_packet_times ht = *t;
            ht.bytes = len;
            a->ho_times[slot] = ht;
            __atomic_store_n(&a->ho_head, head + 1, __ATOMIC_RELEASE);
            semaphore_signal(a->ho_sem);
            continue;
        }
        if (a->io_send.conn_gen_seen != cg) {
            a->io_send.conn_gen_seen = cg;
            cm_spill_reset(&a->io_send.spill);
        }
        const uint32_t outcome = send_packet(a, &a->io_send, a->pkt, len, t);
        t->flags |= outcome;
        if (outcome & CM_T_DROPPED) a->pending_flags |= CM_PKT_DISCONTINUITY;
    }
    t->bytes = bytes;
    // in handoff mode the sender thread records what it sent
    if ((a->send_mode != CM_SEND_HANDOFF || !connected) && !cm_ring_push(a->io_ring, t))
        cm_counter_add(a->counters, CM_C_RING_OVERFLOW, 1);
    return noErr;
}

static OSStatus input_callback(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                               UInt32 frames, AudioBufferList *unused) {
    (void)unused;
    cm_audio *a = ref;
    cm_packet_times t = {0};
    t.entry = mach_continuous_time();
    AudioUnit unit = __atomic_load_n(&a->unit, __ATOMIC_ACQUIRE);
    if (!unit) return noErr;
    const uint64_t gen = __atomic_load_n(&a->generation, __ATOMIC_ACQUIRE);
    if (gen != a->gen_seen) {
        a->gen_seen = gen;
        a->index = 0;
        a->have_sample_time = 0;
        a->pending_flags |= CM_PKT_FORMAT_CHANGED;
    }
    cm_counter_add(a->counters, CM_C_CALLBACKS, 1);
    counter_min_max(a, frames);
    const uint32_t bytes = frames * a->bytes_per_frame;
    t.index = a->index++;
    t.generation = gen;
    t.frames = frames;
    t.host_time = ts->mHostTime;
    t.sample_time = ts->mSampleTime;
    if (bytes > CM_MAX_PAYLOAD || frames > 4096) {
        cm_counter_add(a->counters, CM_C_OVERSIZE, 1);
        return noErr;
    }
    uint8_t *payload = a->pkt + CM_PACKET_HEADER_SIZE;
    a->abl.mNumberBuffers = 1;
    a->abl.mBuffers[0].mNumberChannels = a->fmt.channels;
    a->abl.mBuffers[0].mDataByteSize = bytes;
    a->abl.mBuffers[0].mData = payload;
    OSStatus st = AudioUnitRender(unit, flags, ts, bus, frames, &a->abl);
    t.rendered = mach_continuous_time();
    if (st != noErr) {
        t.flags |= CM_T_RENDER_ERR;
        cm_counter_add(a->counters, CM_C_RENDER_ERR, 1);
        if (!cm_ring_push(a->io_ring, &t)) cm_counter_add(a->counters, CM_C_RING_OVERFLOW, 1);
        return st;
    }
    if (a->have_sample_time && fabs(ts->mSampleTime - a->next_sample_time) > 0.5) {
        a->pending_flags |= CM_PKT_DISCONTINUITY;
        t.flags |= CM_T_DISCONT;
        cm_counter_add(a->counters, CM_C_DISCONT, 1);
    }
    a->next_sample_time = ts->mSampleTime + frames;
    a->have_sample_time = 1;

    uint16_t pflags = a->pending_flags;
    if (__atomic_load_n(&a->muted, __ATOMIC_RELAXED)) {
        memset(payload, 0, bytes);
        pflags |= CM_PKT_MUTED;
    } else {
        update_peak(a, 0, sample_peak(payload, frames, a->fmt.channels, a->fmt.sample_format, 0));
        if (a->fmt.channels > 1) update_peak(a, 1, sample_peak(payload, frames, a->fmt.channels, a->fmt.sample_format, 1));
    }
    if (__atomic_load_n(&a->recording, __ATOMIC_RELAXED) && !cm_byte_ring_write(a->rec_ring, payload, bytes))
        cm_counter_add(a->counters, CM_C_REC_DROPPED, 1);

    // A new connection restarts seq at 1; the first packet it gets carries no stale spill.
    const uint32_t cg = __atomic_load_n(&a->conn_gen, __ATOMIC_ACQUIRE);
    if (cg != a->io_conn_gen) {
        a->io_conn_gen = cg;
        a->seq = 0;
    }
    const bool connected = __atomic_load_n(&a->audio_fd, __ATOMIC_RELAXED) >= 0;

    // The transport thread picks the codec; the encoder follows at the next buffer. Any change
    // (codec, new unit, new connection) restarts it, and the flag makes the PC reset its decoder.
    const uint32_t kg = __atomic_load_n(&a->codec_gen, __ATOMIC_ACQUIRE);
    if (kg != a->opus_key || gen != a->opus_gen || cg != a->opus_conn) {
        a->opus_key = kg;
        a->opus_gen = gen;
        a->opus_conn = cg;
        const uint32_t was = a->opus_on;
        a->opus_on = a->opus && __atomic_load_n(&a->codec_want, __ATOMIC_RELAXED) == CM_CODEC_OPUS &&
                     cm_opus_init(a->opus, a->fmt.sample_rate, __atomic_load_n(&a->codec_frame48, __ATOMIC_RELAXED),
                                  __atomic_load_n(&a->codec_bitrate, __ATOMIC_RELAXED)) == 0;
        if (a->opus_on || was) {
            a->pending_flags |= CM_PKT_FORMAT_CHANGED;
            pflags |= CM_PKT_FORMAT_CHANGED;
        }
    }
    if (a->opus_on) return send_opus(a, ts, frames, payload, (uint16_t)(pflags & CM_PKT_MUTED), connected, cg, &t);

    cm_packet p = {0};
    p.flags = pflags;
    p.payload_bytes = bytes;
    p.seq = connected ? ++a->seq : 0;
    p.frames = frames;
    p.sample_rate = a->fmt.sample_rate;
    p.channels = a->fmt.channels;
    p.sample_format = a->fmt.sample_format;
    p.sample_time = (uint64_t)(ts->mSampleTime < 0 ? 0 : ts->mSampleTime);
    // Host time -> continuous clock: the offset only moves across device sleep.
    const uint64_t cont = mach_continuous_time(), abs_now = mach_absolute_time();
    p.capture_us = ts->mHostTime ? ticks_to_us(a, ts->mHostTime + (cont - abs_now)) : 0;
    p.callback_us = ticks_to_us(a, t.entry);
    cm_wire_packet_header(a->pkt, &p);
    t.seq = p.seq;
    t.bytes = CM_PACKET_HEADER_SIZE + bytes;
    if (connected) a->pending_flags = 0;

    if (!connected) {
        cm_counter_add(a->counters, CM_C_UNSENT, 1);
    } else if (a->send_mode == CM_SEND_HANDOFF) {
        const uint64_t head = __atomic_load_n(&a->ho_head, __ATOMIC_RELAXED);
        const uint64_t tail = __atomic_load_n(&a->ho_tail, __ATOMIC_ACQUIRE);
        if (head - tail >= HANDOFF_SLOTS) {
            cm_counter_add(a->counters, CM_C_HANDOFF_OVF, 1);
            a->pending_flags |= CM_PKT_DISCONTINUITY;
        } else {
            const uint32_t slot = (uint32_t)(head % HANDOFF_SLOTS);
            memcpy(a->ho_slots + (size_t)slot * PACKET_BYTES, a->pkt, t.bytes);
            a->ho_len[slot] = t.bytes;
            a->ho_times[slot] = t;
            __atomic_store_n(&a->ho_head, head + 1, __ATOMIC_RELEASE);
            semaphore_signal(a->ho_sem);
        }
        return noErr;
    } else {
        if (a->io_send.conn_gen_seen != cg) {
            a->io_send.conn_gen_seen = cg;
            cm_spill_reset(&a->io_send.spill);
        }
        t.flags |= send_packet(a, &a->io_send, a->pkt, t.bytes, &t);
        if (t.flags & CM_T_DROPPED) a->pending_flags |= CM_PKT_DISCONTINUITY;
    }
    if (!cm_ring_push(a->io_ring, &t)) cm_counter_add(a->counters, CM_C_RING_OVERFLOW, 1);
    return noErr;
}

const AURenderCallback cm_input_callback = input_callback;

static OSStatus silence_callback(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                                 UInt32 frames, AudioBufferList *io) {
    (void)ref; (void)ts; (void)bus; (void)frames;
    for (UInt32 i = 0; io && i < io->mNumberBuffers; i++) memset(io->mBuffers[i].mData, 0, io->mBuffers[i].mDataByteSize);
    *flags |= kAudioUnitRenderAction_OutputIsSilence;
    return noErr;
}

const AURenderCallback cm_silence_callback = silence_callback;


static uint64_t us_to_abs(const cm_audio *a, uint32_t us) { return (uint64_t)us * 1000ull * a->denom / a->numer; }

static int32_t apply_rt(const cm_audio *a, uint32_t period_us, uint32_t computation_us, uint32_t constraint_us) {
    thread_port_t self = mach_thread_self();
    kern_return_t kr;
    if (!period_us) {
        thread_standard_policy_data_t std = {0};
        kr = thread_policy_set(self, THREAD_STANDARD_POLICY, (thread_policy_t)&std, THREAD_STANDARD_POLICY_COUNT);
    } else {
        thread_time_constraint_policy_data_t p = {
            .period = (uint32_t)us_to_abs(a, period_us),
            .computation = (uint32_t)us_to_abs(a, computation_us),
            .constraint = (uint32_t)us_to_abs(a, constraint_us),
            .preemptible = 1,
        };
        kr = thread_policy_set(self, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
    mach_port_deallocate(mach_task_self(), self);
    return kr;
}

static void *sender_main(void *arg) {
    cm_audio *a = arg;
    pthread_setname_np("com.tetherly.dev.microphone.sender");
    os_workgroup_t joined = NULL;
    os_workgroup_join_token_s token;
    for (;;) {
        semaphore_wait(a->ho_sem);
        if (__atomic_exchange_n(&a->sender_request, 0, __ATOMIC_ACQ_REL)) {
            if (joined) {
                os_workgroup_leave(joined, &token);
                joined = NULL;
            }
            __atomic_store_n(&a->sender_policy_result,
                             apply_rt(a, a->sender_period_us, a->sender_computation_us, a->sender_constraint_us),
                             __ATOMIC_RELAXED);
            os_workgroup_t wg = a->workgroup;
            if (wg && a->sender_join) {
                int r = os_workgroup_join(wg, &token);
                __atomic_store_n(&a->sender_wg_result, r, __ATOMIC_RELAXED);
                if (r == 0) joined = wg;
            } else {
                __atomic_store_n(&a->sender_wg_result, -1, __ATOMIC_RELAXED);
            }
        }
        for (;;) {
            const uint64_t tail = __atomic_load_n(&a->ho_tail, __ATOMIC_RELAXED);
            const uint64_t head = __atomic_load_n(&a->ho_head, __ATOMIC_ACQUIRE);
            if (tail == head) break;
            const uint32_t slot = (uint32_t)(tail % HANDOFF_SLOTS);
            cm_packet_times t = a->ho_times[slot];
            const uint32_t cg = __atomic_load_n(&a->conn_gen, __ATOMIC_ACQUIRE);
            if (a->ho_send.conn_gen_seen != cg) {
                a->ho_send.conn_gen_seen = cg;
                cm_spill_reset(&a->ho_send.spill);
            }
            t.flags |= CM_T_HANDOFF | send_packet(a, &a->ho_send, a->ho_slots + (size_t)slot * PACKET_BYTES, a->ho_len[slot], &t);
            __atomic_store_n(&a->ho_tail, tail + 1, __ATOMIC_RELEASE);
            if (!cm_ring_push(a->sender_ring, &t)) cm_counter_add(a->counters, CM_C_RING_OVERFLOW, 1);
        }
    }
    return NULL;
}

void cm_audio_install(cm_audio *a, AudioUnit unit, cm_format fmt, int send_mode) {
    __atomic_store_n(&a->unit, NULL, __ATOMIC_RELEASE);
    if (!unit) return;
    a->fmt = fmt;
    a->bytes_per_frame = fmt.channels * cm_sample_bytes(fmt.sample_format);
    a->send_mode = send_mode;
    if (send_mode == CM_SEND_HANDOFF) {
        os_workgroup_t wg = NULL;
        UInt32 size = sizeof(wg);
        if (AudioUnitGetProperty(unit, kAudioOutputUnitProperty_OSWorkgroup, kAudioUnitScope_Global, 0, &wg, &size) != noErr)
            wg = NULL;
        a->workgroup = wg;
        if (!a->sender_started) {
            pthread_t th;
            if (pthread_create(&th, NULL, sender_main, a) == 0) {
                pthread_detach(th);
                a->sender_started = 1;
            }
        }
        __atomic_store_n(&a->sender_request, 1, __ATOMIC_RELEASE);
        semaphore_signal(a->ho_sem);
    }
    __atomic_add_fetch(&a->generation, 1, __ATOMIC_ACQ_REL);
    __atomic_store_n(&a->unit, unit, __ATOMIC_RELEASE);
}


static int make_listener(uint16_t port, int *err) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        *err = errno;
        return -1;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in addr = {0};
    addr.sin_len = sizeof addr;
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&addr, sizeof addr) != 0 || listen(fd, 1) != 0) {
        *err = errno;
        close(fd);
        return -1;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    return fd;
}

// -1 fields keep the OS default. SO_NOSIGPIPE and non-blocking mode are always applied.
// The data link hands over a local socketpair: TCP options do not apply there and stay -1.
static void apply_sock_opts(cm_audio *a, int fd, bool record) {
    int one = 1;
    struct sockaddr_storage ss;
    socklen_t sl = sizeof ss;
    const bool tcp = getsockname(fd, (struct sockaddr *)&ss, &sl) == 0 && (ss.ss_family == AF_INET || ss.ss_family == AF_INET6);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    pthread_mutex_lock(&a->info_lock);
    cm_sock_opts o = a->opts;
    pthread_mutex_unlock(&a->info_lock);
    struct { int32_t value; int level; int name; } table[4] = {
        {o.nodelay, IPPROTO_TCP, TCP_NODELAY},
        {o.sndbuf, SOL_SOCKET, SO_SNDBUF},
        {o.notsent_lowat, IPPROTO_TCP, TCP_NOTSENT_LOWAT},
        {o.service_type, SOL_SOCKET, SO_NET_SERVICE_TYPE},
    };
    for (int i = 0; i < 4; i++) {
        if (table[i].value < 0) continue;
        if (!tcp && i != 1) continue;
        int val = table[i].value;
        int rc = setsockopt(fd, table[i].level, table[i].name, &val, sizeof val);
        if (record) __atomic_store_n(&a->opt_results[i], rc == 0 ? 0 : errno, __ATOMIC_RELAXED);
    }
}

static void wake_transport(cm_audio *a) {
    if (a->wake_wr < 0) return;
    const uint8_t b = 1;
    (void)!write(a->wake_wr, &b, 1);  // a full pipe already means "wake up"
}

void cm_transport_set_options(cm_audio *a, const cm_sock_opts *opts) {
    pthread_mutex_lock(&a->info_lock);
    a->opts = *opts;
    pthread_mutex_unlock(&a->info_lock);
    uint32_t q = opts->queue_bytes < 0 ? 0 : (uint32_t)opts->queue_bytes;
    if (q > SPILL_BYTES) q = SPILL_BYTES;
    __atomic_store_n(&a->queue_limit, q, __ATOMIC_RELAXED);
    __atomic_store_n(&a->opts_dirty, 1, __ATOMIC_RELEASE);
    wake_transport(a);
}

void cm_transport_option_results(cm_audio *a, int32_t results[4]) {
    for (int i = 0; i < 4; i++) results[i] = __atomic_load_n(&a->opt_results[i], __ATOMIC_RELAXED);
}

void cm_transport_set_qos(cm_audio *a, uint32_t qos_class) { a->transport_qos = qos_class; }

// A peer that has closed shows up as readable with a zero-byte peek.
static bool peer_alive(int fd) {
    struct pollfd p = {.fd = fd, .events = POLLIN};
    if (poll(&p, 1, 0) <= 0) return true;
    if (p.revents & (POLLERR | POLLHUP | POLLNVAL)) return false;
    uint8_t b;
    ssize_t got = recv(fd, &b, 1, MSG_PEEK | MSG_DONTWAIT);
    if (got > 0) return true;
    return got < 0 && (errno == EAGAIN || errno == EINTR);
}

static void evict_audio(cm_audio *a, int fd) {
    int expect = fd;
    if (!__atomic_compare_exchange_n(&a->audio_fd, &expect, -1, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) return;
    while (__atomic_load_n(&a->audio_busy, __ATOMIC_SEQ_CST)) sched_yield();
    close(fd);
}

// On a low class link the audio socketpair holds ~40 Opus packets (~200 ms) at most: a link that
// falls behind costs dropped packets (concealed on the PC), not a growing delay.
static void limit_low_link(cm_audio *a, int fd) {
    if (!__atomic_load_n(&a->link_low, __ATOMIC_RELAXED)) return;
    int v = 2048;
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &v, sizeof v);
}

// The newest channel wins: the PC opens again only after the old one moved or closed.
static void take_audio(cm_audio *a) {
    int c = __atomic_exchange_n(&a->pending_audio, -1, __ATOMIC_ACQ_REL);
    if (c < 0) return;
    int cur = __atomic_load_n(&a->audio_fd, __ATOMIC_SEQ_CST);
    if (cur >= 0) evict_audio(a, cur);
    apply_sock_opts(a, c, true);
    limit_low_link(a, c);
    // conn_gen is bumped before the fd is published: a sender that sees the new fd also sees the
    // new generation, so seq restarts at 1 and no stale spill reaches the new client.
    __atomic_add_fetch(&a->conn_gen, 1, __ATOMIC_SEQ_CST);
    __atomic_store_n(&a->audio_fd, c, __ATOMIC_SEQ_CST);
    cm_counter_add(a->counters, CM_C_AUDIO_CONNECTS, 1);
}

// Opus only when the PC said it decodes it and the link is low class (its own channel class or
// ours), and only at a rate libopus takes; PCM everywhere else, as the lowest latency path.
// Publishes the choice to the input callback and into the stream info (a FormatChange follows
// when it moved). Transport thread only.
static void decide_codec(cm_audio *a) {
    const bool low = __atomic_load_n(&a->link_low, __ATOMIC_RELAXED) != 0;
    pthread_mutex_lock(&a->info_lock);
    const uint32_t rate = a->info.sample_rate;
    uint32_t want = CM_CODEC_PCM, frame48 = 240, bitrate = 48000;
    if (a->have_pc_req && (a->pc_req.caps & CM_CAPS_OPUS) && (a->pc_req.want == CM_CODEC_OPUS || low) &&
        cm_opus_rate_ok(rate)) {
        want = CM_CODEC_OPUS;
        if (a->pc_req.frame_48k) frame48 = a->pc_req.frame_48k <= 120 ? 120 : 240;
        if (a->pc_req.bitrate) bitrate = a->pc_req.bitrate;
    }
    if (want != __atomic_load_n(&a->codec_want, __ATOMIC_RELAXED) ||
        frame48 != __atomic_load_n(&a->codec_frame48, __ATOMIC_RELAXED) ||
        bitrate != __atomic_load_n(&a->codec_bitrate, __ATOMIC_RELAXED)) {
        __atomic_store_n(&a->codec_want, want, __ATOMIC_RELAXED);
        __atomic_store_n(&a->codec_frame48, frame48, __ATOMIC_RELAXED);
        __atomic_store_n(&a->codec_bitrate, bitrate, __ATOMIC_RELAXED);
        __atomic_add_fetch(&a->codec_gen, 1, __ATOMIC_RELEASE);
    }
    const uint16_t frames = want == CM_CODEC_OPUS ? (uint16_t)(frame48 * rate / 48000u) : 0;
    if (a->info.codec != want || a->info.codec_frames != frames) {
        a->info.codec = (uint16_t)want;
        a->info.codec_frames = frames;
        a->format_seq++;
    }
    pthread_mutex_unlock(&a->info_lock);
}

static void close_side(cm_audio *a) {
    if (a->side_fd >= 0) close(a->side_fd);
    a->side_fd = -1;
    a->rx_len = 0;
    a->tx_len = 0;
    // a new sideband asks again; until then (or from a PC that never asks) the audio is PCM
    a->have_pc_req = 0;
    __atomic_store_n(&a->side_up, 0, __ATOMIC_RELAXED);
}

// Whole messages or nothing, so a backed-up socket never corrupts the framing.
static bool enqueue(cm_audio *a, const uint8_t *msg, size_t len) {
    if (a->tx_len + len > TX_BYTES) {
        cm_counter_add(a->counters, CM_C_SIDE_DROPPED, 1);
        return false;
    }
    memcpy(a->tx + a->tx_len, msg, len);
    a->tx_len += len;
    return true;
}

static void flush_tx(cm_audio *a) {
    size_t off = 0;
    while (off < a->tx_len) {
        ssize_t w = send(a->side_fd, a->tx + off, a->tx_len - off, MSG_DONTWAIT);
        if (w > 0) {
            off += (size_t)w;
            continue;
        }
        if (w < 0 && (errno == EAGAIN || errno == EINTR)) break;
        close_side(a);
        return;
    }
    if (off) {
        memmove(a->tx, a->tx + off, a->tx_len - off);
        a->tx_len -= off;
    }
}

static void take_side(cm_audio *a) {
    int c = __atomic_exchange_n(&a->pending_side, -1, __ATOMIC_ACQ_REL);
    if (c < 0) return;
    if (a->side_fd >= 0) close_side(a);
    apply_sock_opts(a, c, false);
    a->side_fd = c;
    __atomic_store_n(&a->side_up, 1, __ATOMIC_RELAXED);
    cm_counter_add(a->counters, CM_C_SIDE_CONNECTS, 1);
    decide_codec(a);  // Hello reports the codec in force now (PCM until this PC asks)

    uint8_t hello[CM_HELLO_FIXED_SIZE + 2 * NAME_MAX_BYTES];
    pthread_mutex_lock(&a->info_lock);
    size_t len = cm_wire_hello(hello, sizeof hello, &a->info, a->device, a->device_len, a->input, a->input_len);
    a->format_seq_sent = a->format_seq;  // Hello already describes the current format
    pthread_mutex_unlock(&a->info_lock);
    enqueue(a, hello, len);
    flush_tx(a);
}

static void handle_rx(cm_audio *a, uint64_t t2) {
    size_t off = 0;
    for (;;) {
        uint16_t type = 0;
        int64_t len = cm_wire_frame(a->rx + off, a->rx_len - off, &type);
        if (len == 0) break;
        if (len < 0) {
            cm_counter_add(a->counters, CM_C_PROTO_ERR, 1);
            close_side(a);
            return;
        }
        const uint8_t *m = a->rx + off;
        if (type == CM_MSG_CLOCK_PING && len >= CM_CLOCK_PING_SIZE) {
            cm_counter_add(a->counters, CM_C_PINGS, 1);
            uint8_t pong[CM_CLOCK_PONG_SIZE];
            if (a->tx_len) flush_tx(a);
            if (a->side_fd < 0) return;
            const uint32_t seq = cm_get32(m + 8);
            const uint64_t t1 = cm_get64(m + 16);
            // t3 as late as possible: straight into send() when nothing is queued ahead of it.
            cm_wire_clock_pong(pong, seq, t1, t2, now_us(a));
            if (a->tx_len == 0) {
                ssize_t w = send(a->side_fd, pong, sizeof pong, MSG_DONTWAIT);
                if (w < 0) w = 0;
                if ((size_t)w < sizeof pong) {
                    memcpy(a->tx, pong + w, sizeof pong - (size_t)w);
                    a->tx_len = sizeof pong - (size_t)w;
                }
            } else {
                enqueue(a, pong, sizeof pong);
            }
        } else if (type == CM_MSG_CODEC_REQUEST && cm_wire_read_codec_request(m, (size_t)len, &a->pc_req)) {
            a->have_pc_req = 1;
            decide_codec(a);  // announce_format sends the FormatChange this loop
        }
        off += (size_t)len;
    }
    if (off) {
        memmove(a->rx, a->rx + off, a->rx_len - off);
        a->rx_len -= off;
    }
}

static void read_side(cm_audio *a) {
    ssize_t got = recv(a->side_fd, a->rx + a->rx_len, RX_BYTES - a->rx_len, MSG_DONTWAIT);
    const uint64_t t2 = now_us(a);
    if (got == 0 || (got < 0 && errno != EAGAIN && errno != EINTR)) {
        close_side(a);
        return;
    }
    if (got < 0) return;
    a->rx_len += (size_t)got;
    handle_rx(a, t2);
}

static void announce_format(cm_audio *a) {
    pthread_mutex_lock(&a->info_lock);
    if (a->format_seq != a->format_seq_sent) {
        if (a->side_fd >= 0) {
            uint8_t msg[CM_FORMAT_CHANGE_SIZE];
            cm_wire_format_change(msg, &a->info);
            enqueue(a, msg, sizeof msg);
            flush_tx(a);
        }
        a->format_seq_sent = a->format_seq;
    }
    pthread_mutex_unlock(&a->info_lock);
}

static void send_stats(cm_audio *a) {
    if (a->side_fd < 0) return;
    const uint64_t now = now_us(a);
    if (now - a->last_stats_us < 1000000) return;
    a->last_stats_us = now;
    pthread_mutex_lock(&a->info_lock);
    const int on = a->opts.stats;
    pthread_mutex_unlock(&a->info_lock);
    if (on != 1) return;
    cm_stats s = {
        .packets_captured = cm_counter_load(a->counters, CM_C_CALLBACKS),
        .packets_sent = cm_counter_load(a->counters, CM_C_PACKETS_SENT),
        .packets_dropped = cm_counter_load(a->counters, CM_C_DROPPED) + cm_counter_load(a->counters, CM_C_HANDOFF_OVF),
        .render_errors = cm_counter_load(a->counters, CM_C_RENDER_ERR),
        .interruptions = (uint32_t)cm_counter_load(a->counters, CM_C_INTERRUPTIONS),
        .route_changes = (uint32_t)cm_counter_load(a->counters, CM_C_ROUTE_CHANGES),
    };
    uint8_t msg[CM_STATS_SIZE];
    cm_wire_stats(msg, &s);
    enqueue(a, msg, sizeof msg);
}

// until Stats is due, else until a socket or the wake pipe has something (a fixed 50 ms tick
// used to delay FormatChange)
static int poll_timeout_ms(cm_audio *a) {
    if (a->wake_rd < 0) return 50;
    int t = -1;
    if (a->side_fd >= 0) {
        pthread_mutex_lock(&a->info_lock);
        const int on = a->opts.stats;
        pthread_mutex_unlock(&a->info_lock);
        if (on == 1) {
            const uint64_t now = now_us(a), due = a->last_stats_us + 1000000;
            const int ms = due > now ? (int)((due - now + 999) / 1000) : 0;
            if (t < 0 || ms < t) t = ms;
        }
    }
    return t;
}

static void *transport_main(void *arg) {
    cm_audio *a = arg;
    pthread_setname_np("com.tetherly.dev.microphone.transport");
    if (a->transport_qos) pthread_set_qos_class_self_np((qos_class_t)a->transport_qos, 0);
    for (;;) {
        take_audio(a);
        take_side(a);
        if (__atomic_exchange_n(&a->opts_dirty, 0, __ATOMIC_ACQ_REL)) {
            int cur = __atomic_load_n(&a->audio_fd, __ATOMIC_SEQ_CST);
            if (cur >= 0) {
                apply_sock_opts(a, cur, true);
                limit_low_link(a, cur);
            }
        }
        // the link class, the PC's request or the stream rate may have moved
        decide_codec(a);
        struct pollfd pf[3];
        int n = 0;
        // poll ignores a negative fd (no wake pipe).
        pf[n++] = (struct pollfd){.fd = a->wake_rd, .events = POLLIN};
        const int afd = __atomic_load_n(&a->audio_fd, __ATOMIC_SEQ_CST);
        int ai = -1, si = -1;
        if (afd >= 0) {
            ai = n;
            pf[n++] = (struct pollfd){.fd = afd, .events = POLLIN};
        }
        if (a->side_fd >= 0) {
            si = n;
            pf[n++] = (struct pollfd){.fd = a->side_fd, .events = (short)(POLLIN | (a->tx_len ? POLLOUT : 0))};
        }
        poll(pf, (nfds_t)n, poll_timeout_ms(a));

        if (pf[0].revents & POLLIN) {
            uint8_t sink[64];
            while (read(a->wake_rd, sink, sizeof sink) > 0) {}
        }
        // The receiver never sends on the audio stream, so readable means closed (or junk to discard).
        if (ai >= 0 && pf[ai].revents && __atomic_load_n(&a->audio_fd, __ATOMIC_SEQ_CST) == afd) {
            if (peer_alive(afd)) {
                uint8_t junk[256];
                while (recv(afd, junk, sizeof junk, MSG_DONTWAIT) > 0) {}
            } else {
                evict_audio(a, afd);
            }
        }
        if (si >= 0 && a->side_fd >= 0 && (pf[si].revents & (POLLIN | POLLHUP | POLLERR))) read_side(a);
        announce_format(a);
        send_stats(a);
        if (a->side_fd >= 0 && a->tx_len) flush_tx(a);
    }
    return NULL;
}

static void adopt(cm_audio *a, int *slot, int fd) {
    int old = __atomic_exchange_n(slot, fd, __ATOMIC_ACQ_REL);
    if (old >= 0) close(old);
    wake_transport(a);
}

void cm_transport_adopt_audio(cm_audio *a, int fd) { adopt(a, &a->pending_audio, fd); }
void cm_transport_adopt_sideband(cm_audio *a, int fd) { adopt(a, &a->pending_side, fd); }

void cm_transport_set_link_class(cm_audio *a, bool low) {
    __atomic_store_n(&a->link_low, low ? 1u : 0u, __ATOMIC_RELAXED);
    wake_transport(a);
}

int cm_transport_start(cm_audio *a) {
    int err = 0;
    pthread_t t;
    if ((err = pthread_create(&t, NULL, transport_main, a)) != 0) return err;
    pthread_detach(t);
    return 0;
}

void cm_transport_set_info(cm_audio *a, const cm_stream_info *info, const uint8_t *device, uint32_t device_len,
                           const uint8_t *input, uint32_t input_len, bool announce) {
    pthread_mutex_lock(&a->info_lock);
    // the codec fields are the transport thread's (decide_codec), not the app's
    const uint16_t codec = a->info.codec, codec_frames = a->info.codec_frames;
    a->info = *info;
    a->info.codec = codec;
    a->info.codec_frames = codec_frames;
    if (device) {
        a->device_len = device_len > NAME_MAX_BYTES ? NAME_MAX_BYTES : device_len;
        memcpy(a->device, device, a->device_len);
    }
    if (input) {
        a->input_len = input_len > NAME_MAX_BYTES ? NAME_MAX_BYTES : input_len;
        memcpy(a->input, input, a->input_len);
    }
    if (announce) a->format_seq++;
    pthread_mutex_unlock(&a->info_lock);
    // always: a new rate can change the codec (decide_codec runs on the transport thread)
    wake_transport(a);
}

bool cm_audio_connected(cm_audio *a) { return __atomic_load_n(&a->audio_fd, __ATOMIC_RELAXED) >= 0; }
bool cm_sideband_connected(cm_audio *a) { return __atomic_load_n(&a->side_up, __ATOMIC_RELAXED) != 0; }


static void *drain_main(void *arg) {
    int fd = (int)(intptr_t)arg;
    static uint8_t sink[1 << 16];
    while (recv(fd, sink, sizeof sink, 0) > 0) {}
    close(fd);
    return NULL;
}

int cm_bench_send(uint32_t size, uint32_t count, uint32_t gap_us, uint64_t *out_ticks) {
    int err = 0;
    int l = make_listener(0, &err);
    if (l < 0) return err;
    struct sockaddr_in addr = {0};
    socklen_t alen = sizeof addr;
    getsockname(l, (struct sockaddr *)&addr, &alen);
    int c = socket(AF_INET, SOCK_STREAM, 0);
    if (c < 0 || connect(c, (struct sockaddr *)&addr, sizeof addr) != 0) {
        err = errno;
        if (c >= 0) close(c);
        close(l);
        return err;
    }
    pthread_t t;
    if ((err = pthread_create(&t, NULL, drain_main, (void *)(intptr_t)c)) != 0) {
        close(c);
        close(l);
        return err;
    }
    pthread_detach(t);
    struct pollfd p = {.fd = l, .events = POLLIN};
    poll(&p, 1, 1000);
    int s = accept(l, NULL, NULL);
    close(l);
    if (s < 0) return errno;
    int one = 1, sndbuf = 8192;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(s, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof sndbuf);
    fcntl(s, F_SETFL, fcntl(s, F_GETFL) | O_NONBLOCK);
    uint8_t *payload = malloc(size);
    memset(payload, 0x5A, size);
    for (uint32_t i = 0; i < count; i++) {
        uint64_t t0 = mach_continuous_time();
        size_t off = 0;
        while (off < size) {
            ssize_t w = send(s, payload + off, size - off, MSG_DONTWAIT);
            if (w > 0) off += (size_t)w;
            else if (w < 0 && errno != EAGAIN && errno != EINTR) break;
        }
        out_ticks[i] = mach_continuous_time() - t0;
        if (gap_us) usleep(gap_us);
    }
    free(payload);
    close(s);
    return 0;
}
