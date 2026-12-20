#include "cf_stream.h"
#include "cf_pace.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach/thread_policy.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdlib.h>
#include <string.h>
#include <sys/qos.h>
#include <sys/socket.h>
#include <sys/uio.h>
#include <unistd.h>

#define SLOT_COUNT 64
#define MAX_NALS 128
#define MAX_PARAM_SETS 4
#define SCRATCH_BYTES (8u << 20)
#define SOCKET_SNDBUF (4 << 20)
#define SEND_STALL_MS 1000
#define NAME_MAX_BYTES 1024
#define TX_BYTES 65536
#define RX_BYTES CF_MAX_MESSAGE_SIZE

// non-blocking video writes with a poll() wait on EAGAIN; 0 = plain blocking (the bench compares)
#define VIDEO_NONBLOCKING 1

#define CL _Alignas(64)

struct cf_video {
    // Capture delegate (video queue).
    CL VTCompressionSessionRef session;
    CFDictionaryRef force_idr;
    cf_ring *capture_ring;
    uint64_t *counters;
    uint64_t sink_seq;
    uint64_t sink_generation;
    uint64_t submit_index;
    int64_t last_kept_us;   // decimation: PTS of the last frame handed to the encoder
    int have_kept;
    cf_frame_times slots[SLOT_COUNT];

    // Output callback (VideoToolbox thread; one session at a time).
    CL uint64_t last_index;
    uint16_t codec;  // CF_CODEC_*; written on the capture queue while no session is installed
    uint64_t last_callback;
    int have_last;
    uint32_t seen_conn_gen;
    int awaiting_idr;
    uint32_t await_frames;
    uint32_t next_frame_id;
    cf_ring *stats_ring;
    cf_ring *side_ring;
    uint8_t *scratch;
    uint8_t sei[CF_SEI_MAX];
    cf_nal nals[MAX_NALS];
    struct iovec iov[2 * (MAX_NALS + MAX_PARAM_SETS) + 2];

    // Per-frame protocol/send settings (atomics; written by cf_transport_set_options).
    CL int32_t opt_congestion_bytes;
    int32_t opt_sei, opt_aud, opt_frame_timing, opt_write_mode;
    int congested;  // output callback only: skipping frames because of the backlog

    // Socket options (guarded by info_lock; applied by the transport thread).
    cf_sock_opts opts;
    int32_t opt_results[14];
    uint32_t opts_dirty;  // atomic
    // Transport-thread scheduling policy request (atomics).
    uint32_t policy_request;
    uint32_t rt_period_us, rt_computation_us, rt_constraint_us;
    int32_t rt_preemptible, precedence;
    int32_t policy_result;
    uint32_t transport_qos;
    int32_t flush_each_frame;  // atomic
    // Per-thread RT requests: [0] capture delegate, [1] encoder callback (atomics).
    uint32_t thr_request[2];
    uint32_t thr_period[2], thr_computation[2], thr_constraint[2];
    int32_t thr_preemptible[2], thr_result[2];

    // Shared, atomics only.
    CL uint32_t idr_request;
    cf_inflight gate;           // frames in the encoder (capture queue and output callback)
    uint32_t max_inflight;      // 0 = no limit
    cf_wake wake;               // transport wake-up, coalesced
    int wake_rd, wake_wr;       // self-pipe; written by any thread, read by the transport thread
    uint32_t min_interval_us;   // sensor-120 decimation, 0 = off
    int32_t profile_request;    // last SetProfile value, -1 = none pending
    uint32_t stream_state;      // reason << 16 | state (CF_STREAM_STATE_*)
    uint32_t state_seq;         // bumped on each change
    CL int video_fd;
    CL uint32_t video_busy;
    CL uint32_t conn_gen;
    uint32_t side_up;
    uint32_t level;
    uint64_t last_sent_ticks;      // output callback, every sent frame
    uint64_t rebuild_old_last;     // set when the session is cleared
    uint64_t rebuild_new_first;    // first frame sent after a rebuild started; 0 = pending
    uint32_t rebuild_pending;      // 1 between session clear and the first new send
    uint32_t idle_width, idle_height;
    uint64_t idle_frames;
    uint32_t session_width, session_height;
    uint64_t mismatch_frames;
    uint32_t mismatch_width, mismatch_height;

    // Transport thread.
    CL int pending_video;  // atomic: a data link channel's socket end, taken by the transport thread
    int pending_side;      // atomic, likewise
    int side_fd;
    uint32_t state_seq_sent;
    size_t rx_len;
    size_t tx_len;
    uint8_t rx[RX_BYTES];
    uint8_t tx[TX_BYTES];
    double us_per_tick;
    uint64_t numer;
    uint64_t denom;

    // Stream description, guarded by info_lock (never taken on the frame path).
    pthread_mutex_t info_lock;
    cf_stream_info info;
    uint8_t name[NAME_MAX_BYTES];
    uint32_t name_len;
    uint64_t format_seq;
    uint64_t format_seq_sent;
};

static void out_callback(void *ctx, void *ref, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample);
const VTCompressionOutputCallback cf_vt_output_callback = out_callback;

// Counters for write_all's EAGAIN waits (set once from cf_video_create; one video object per app).
static uint64_t *write_all_counters;
static inline void apply_thread_request(cf_video *v, int which);

cf_video *cf_video_create(cf_ring *capture_ring, uint64_t *counters) {
    cf_video *v = NULL;
    if (posix_memalign((void **)&v, 64, sizeof(cf_video)) != 0) return NULL;
    memset(v, 0, sizeof(*v));
    v->capture_ring = capture_ring;
    v->counters = counters;
    write_all_counters = counters;
    v->stats_ring = cf_ring_create(1024);
    v->side_ring = cf_ring_create(1024);
    v->scratch = malloc(SCRATCH_BYTES);
    memset(v->scratch, 0, SCRATCH_BYTES);  // fault the pages in now, not on the first big frame
    v->video_fd = -1;
    v->side_fd = -1;
    v->wake_rd = v->wake_wr = -1;
    int wp[2];
    if (pipe(wp) == 0) {
        for (int i = 0; i < 2; i++) {
            fcntl(wp[i], F_SETFL, fcntl(wp[i], F_GETFL) | O_NONBLOCK);
            fcntl(wp[i], F_SETFD, FD_CLOEXEC);
        }
        v->wake_rd = wp[0];
        v->wake_wr = wp[1];
    }
    v->pending_video = -1;
    v->pending_side = -1;
    v->next_frame_id = 1;
    v->codec = CF_CODEC_H264;
    v->profile_request = -1;
    // Shipped known-good socket/protocol configuration; everything else "not set" (-1).
    v->opts = (cf_sock_opts){
        .nodelay = 1, .sndbuf = SOCKET_SNDBUF, .rcvbuf = -1, .notsent_lowat = -1, .service_type = -1,
        .keepalive = -1, .keepidle = -1, .keepintvl = -1, .keepcnt = -1,
        .write_mode = 0, .congestion_bytes = 0, .sei = 1, .aud = 1, .frame_timing = 1,
    };
    for (int i = 0; i < 14; i++) v->opt_results[i] = -1;
    v->opt_sei = 1;
    v->opt_aud = 1;
    v->opt_frame_timing = 1;
    v->policy_result = -1;
    v->precedence = -1;
    v->transport_qos = QOS_CLASS_USER_INTERACTIVE;
    v->thr_result[0] = v->thr_result[1] = -1;
    const void *k[] = {kVTEncodeFrameOptionKey_ForceKeyFrame};
    const void *val[] = {kCFBooleanTrue};
    v->force_idr = CFDictionaryCreate(NULL, k, val, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    v->numer = tb.numer;
    v->denom = tb.denom;
    v->us_per_tick = (double)tb.numer / (double)tb.denom / 1000.0;
    pthread_mutex_init(&v->info_lock, NULL);
    return v;
}

cf_ring *cf_video_stats_ring(cf_video *v) { return v->stats_ring; }
uint64_t *cf_video_counters(cf_video *v) { return v->counters; }

void cf_video_set_session(cf_video *v, VTCompressionSessionRef session, uint32_t width, uint32_t height) {
    cf_inflight_reset(&v->gate);
    v->session_width = width;
    v->session_height = height;
    if (!session && v->session) {
        __atomic_store_n(&v->rebuild_old_last, __atomic_load_n(&v->last_sent_ticks, __ATOMIC_RELAXED), __ATOMIC_RELAXED);
        __atomic_store_n(&v->rebuild_new_first, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&v->idle_frames, 0, __ATOMIC_RELAXED);
        __atomic_store_n(&v->rebuild_pending, 1, __ATOMIC_RELEASE);
    }
    v->session = session;
}

bool cf_video_take_rebuild(cf_video *v, uint64_t *old_last, uint64_t *new_first) {
    uint64_t first = __atomic_load_n(&v->rebuild_new_first, __ATOMIC_ACQUIRE);
    if (!first) return false;
    *old_last = __atomic_load_n(&v->rebuild_old_last, __ATOMIC_RELAXED);
    *new_first = first;
    __atomic_store_n(&v->rebuild_new_first, 0, __ATOMIC_RELAXED);
    return true;
}

void cf_video_mismatch(cf_video *v, uint32_t *width, uint32_t *height, uint64_t *frames) {
    *width = __atomic_load_n(&v->mismatch_width, __ATOMIC_RELAXED);
    *height = __atomic_load_n(&v->mismatch_height, __ATOMIC_RELAXED);
    *frames = __atomic_load_n(&v->mismatch_frames, __ATOMIC_ACQUIRE);
}

void cf_video_idle_frames(cf_video *v, uint32_t *width, uint32_t *height, uint64_t *frames) {
    *width = __atomic_load_n(&v->idle_width, __ATOMIC_RELAXED);
    *height = __atomic_load_n(&v->idle_height, __ATOMIC_RELAXED);
    *frames = __atomic_load_n(&v->idle_frames, __ATOMIC_ACQUIRE);
}

void cf_video_set_codec(cf_video *v, uint16_t codec) { v->codec = codec == CF_CODEC_HEVC ? CF_CODEC_HEVC : CF_CODEC_H264; }

void cf_video_set_max_inflight(cf_video *v, uint32_t n) { __atomic_store_n(&v->max_inflight, n, __ATOMIC_RELAXED); }

// at most one 1-byte write per wake, from any thread
static void wake_transport(cf_video *v) {
    if (v->wake_wr >= 0 && cf_wake_arm(&v->wake)) {
        uint8_t b = 1;
        (void)!write(v->wake_wr, &b, 1);
    }
}

void cf_video_set_min_interval(cf_video *v, uint32_t us) {
    __atomic_store_n(&v->min_interval_us, us, __ATOMIC_RELAXED);
}

bool cf_transport_take_profile_request(cf_video *v, uint32_t *profile) {
    int32_t p = __atomic_exchange_n(&v->profile_request, -1, __ATOMIC_ACQ_REL);
    if (p < 0) return false;
    *profile = (uint32_t)p;
    return true;
}

void cf_video_request_idr(cf_video *v) { __atomic_store_n(&v->idr_request, 1, __ATOMIC_RELEASE); }

bool cf_video_connected(cf_video *v) { return __atomic_load_n(&v->video_fd, __ATOMIC_RELAXED) >= 0; }
bool cf_sideband_connected(cf_video *v) { return __atomic_load_n(&v->side_up, __ATOMIC_RELAXED) != 0; }
uint32_t cf_video_level(cf_video *v) { return __atomic_load_n(&v->level, __ATOMIC_RELAXED); }


void cf_video_on_frame(cf_video *v, CMSampleBufferRef sample) {
    cf_frame_times t = {0};
    t.delegate_entry = mach_continuous_time();
    apply_thread_request(v, 0);
    uint64_t gen = cf_counter_load(v->counters, CF_C_GENERATION);
    if (gen != v->sink_generation) {
        v->sink_generation = gen;
        v->sink_seq = 0;
    }
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sample);
    t.seq = v->sink_seq++;
    t.generation = gen;
    t.pts_value = pts.value;
    t.pts_timescale = pts.timescale;

    VTCompressionSessionRef session = v->session;
    uint32_t min_interval = __atomic_load_n(&v->min_interval_us, __ATOMIC_RELAXED);
    if (min_interval && session && pts.timescale > 0) {
        // sensor 120, encode 60: every second frame is skipped before the encoder
        int64_t pts_us = (int64_t)(((__int128)pts.value * 1000000) / pts.timescale);
        if (v->have_kept && pts_us >= v->last_kept_us && pts_us - v->last_kept_us < (int64_t)min_interval) {
            cf_counter_add(v->counters, CF_C_DECIMATED, 1);
            cf_counter_add(v->counters, CF_C_FRAMES, 1);
            return;
        }
        v->last_kept_us = pts_us;
        v->have_kept = 1;
    } else if (!min_interval) {
        v->have_kept = 0;
    }
    CVImageBufferRef image = session ? CMSampleBufferGetImageBuffer(sample) : NULL;
    if (image && !cf_inflight_admit(&v->gate, __atomic_load_n(&v->max_inflight, __ATOMIC_RELAXED))) {
        // encoder behind: skipping needs no IDR; a pending IDR request waits for the next frame
        cf_counter_add(v->counters, CF_C_INFLIGHT_SKIP, 1);
        image = NULL;
    }
    if (!session) {
        // Encoder being rebuilt: record what the camera is delivering (not on the streaming path).
        CVImageBufferRef idle = CMSampleBufferGetImageBuffer(sample);
        if (idle) {
            __atomic_store_n(&v->idle_width, (uint32_t)CVPixelBufferGetWidth(idle), __ATOMIC_RELAXED);
            __atomic_store_n(&v->idle_height, (uint32_t)CVPixelBufferGetHeight(idle), __ATOMIC_RELAXED);
            __atomic_add_fetch(&v->idle_frames, 1, __ATOMIC_RELEASE);
        }
    }
    if (image) {
        uint32_t iw = (uint32_t)CVPixelBufferGetWidth(image), ih = (uint32_t)CVPixelBufferGetHeight(image);
        if (iw != v->session_width || ih != v->session_height) {
            __atomic_store_n(&v->mismatch_width, iw, __ATOMIC_RELAXED);
            __atomic_store_n(&v->mismatch_height, ih, __ATOMIC_RELAXED);
            __atomic_add_fetch(&v->mismatch_frames, 1, __ATOMIC_RELEASE);
        }
        CFDictionaryRef props = NULL;
        if (__atomic_load_n(&v->idr_request, __ATOMIC_RELAXED) && __atomic_exchange_n(&v->idr_request, 0, __ATOMIC_ACQ_REL))
            props = v->force_idr;
        uint64_t index = v->submit_index++;
        // The slot is complete before the encoder can see the refcon; the callback copies it.
        t.encode_submit = mach_continuous_time();
        v->slots[index & (SLOT_COUNT - 1)] = t;
        cf_inflight_submitted(&v->gate);
        OSStatus st = VTCompressionSessionEncodeFrame(session, image, pts, kCMTimeInvalid, props, (void *)(uintptr_t)index, NULL);
        if (st != noErr) {
            cf_inflight_done(&v->gate);
            cf_counter_add(v->counters, CF_C_ENC_SUBMIT_ERR, 1);
            if (props) cf_video_request_idr(v);
        } else if (__atomic_load_n(&v->flush_each_frame, __ATOMIC_RELAXED)) {
            // enc.flushEachFrame: no measured gain; blocks until the output callback ran
            VTCompressionSessionCompleteFrames(session, pts);
        }
    }
    t.delegate_exit = mach_continuous_time();
    if (!cf_ring_push(v->capture_ring, &t)) cf_counter_add(v->counters, CF_C_RING_OVERFLOW, 1);
    cf_counter_add(v->counters, CF_C_FRAMES, 1);
}

static int write_all(int fd, struct iovec *iov, int n) {
    while (n > 0) {
        ssize_t w = writev(fd, iov, n);
        if (w < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN) {
                if (write_all_counters) cf_counter_add(write_all_counters, CF_C_SEND_WAITS, 1);
                struct pollfd p = {.fd = fd, .events = POLLOUT};
                if (poll(&p, 1, SEND_STALL_MS) <= 0 || (p.revents & (POLLERR | POLLHUP | POLLNVAL))) return -1;
                continue;
            }
            return -1;
        }
        size_t left = (size_t)w;
        while (n > 0 && left >= iov->iov_len) {
            left -= iov->iov_len;
            iov++;
            n--;
        }
        if (n > 0) {
            iov->iov_base = (uint8_t *)iov->iov_base + left;
            iov->iov_len -= left;
        }
    }
    return 0;
}

static void finish(cf_video *v, const cf_frame_times *r) {
    if (!cf_ring_push(v->stats_ring, r)) cf_counter_add(v->counters, CF_C_STATS_RING_OVERFLOW, 1);
    if ((r->flags & CF_F_SENT) && __atomic_load_n(&v->opt_frame_timing, __ATOMIC_RELAXED)) {
        if (!cf_ring_push(v->side_ring, r)) cf_counter_add(v->counters, CF_C_SIDE_RING_OVERFLOW, 1);
        // after the writev so video never waits; only a connected sideband needs FrameTiming at once
        else if (__atomic_load_n(&v->side_up, __ATOMIC_RELAXED)) wake_transport(v);
    }
}

// drop-to-next-IDR backlog: unsent plus unacked bytes (SO_NWRITE), only with the policy on
static bool backlogged(cf_video *v, int fd, int32_t limit) {
    int queued = 0;
    socklen_t len = sizeof queued;
    if (getsockopt(fd, SOL_SOCKET, SO_NWRITE, &queued, &len) != 0) return false;
    if ((uint64_t)queued > cf_counter_load(v->counters, CF_C_QUEUE_MAX))
        __atomic_store_n(&v->counters[CF_C_QUEUE_MAX], (uint64_t)queued, __ATOMIC_RELAXED);
    return queued > limit;
}

static void out_callback(void *ctx, void *ref, OSStatus status, VTEncodeInfoFlags flags, CMSampleBufferRef sample) {
    uint64_t now = mach_continuous_time();
    if (ref == cf_warmup_refcon()) return;
    cf_video *v = ctx;
    apply_thread_request(v, 1);
    uint64_t index = (uintptr_t)ref;
    cf_frame_times r = v->slots[index & (SLOT_COUNT - 1)];
    r.encode_first_callback = now;
    r.encode_last_callback = now;
    r.callbacks = 1;

    // More than one callback for the same source frame means slices are delivered progressively.
    if (v->have_last && index == v->last_index) {
        cf_counter_add(v->counters, CF_C_EXTRA_CALLBACKS, 1);
        uint64_t spread = now - v->last_callback;
        if (spread > cf_counter_load(v->counters, CF_C_MAX_CB_SPREAD))
            __atomic_store_n(&v->counters[CF_C_MAX_CB_SPREAD], spread, __ATOMIC_RELAXED);
    } else {
        v->last_callback = now;
        cf_inflight_done(&v->gate);
    }
    v->last_index = index;
    v->have_last = 1;

    if (status != noErr || !sample) {
        r.flags |= CF_F_ENC_ERROR;
        cf_counter_add(v->counters, CF_C_ENC_ERROR, 1);
        finish(v, &r);
        return;
    }
    if (flags & kVTEncodeInfo_FrameDropped) {
        r.flags |= CF_F_ENC_DROPPED;
        cf_counter_add(v->counters, CF_C_ENC_DROPPED, 1);
        finish(v, &r);
        return;
    }
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sample);
    size_t contiguous = 0, total = 0;
    char *bytes = NULL;
    if (!block || CMBlockBufferGetDataPointer(block, 0, &contiguous, &total, &bytes) != kCMBlockBufferNoErr) {
        r.flags |= CF_F_ENC_ERROR;
        cf_counter_add(v->counters, CF_C_ENC_ERROR, 1);
        finish(v, &r);
        return;
    }
    if (contiguous < total) {
        cf_counter_add(v->counters, CF_C_NONCONTIG, 1);
        if (total > SCRATCH_BYTES || CMBlockBufferCopyDataBytes(block, 0, total, v->scratch) != kCMBlockBufferNoErr) {
            r.flags |= CF_F_ENC_ERROR;
            cf_counter_add(v->counters, CF_C_ENC_ERROR, 1);
            finish(v, &r);
            return;
        }
        bytes = (char *)v->scratch;
    }
    const uint8_t *p = (const uint8_t *)bytes;
    int is_idr = 0, slices = 0;
    const int hevc = v->codec == CF_CODEC_HEVC;
    int n = hevc ? cf_avcc_scan_hevc(p, total, 4, v->nals, MAX_NALS, &is_idr, &slices)
                 : cf_avcc_scan(p, total, 4, v->nals, MAX_NALS, &is_idr, &slices);
    if (n < 0) {
        r.flags |= CF_F_ENC_ERROR;
        cf_counter_add(v->counters, CF_C_ENC_ERROR, 1);
        finish(v, &r);
        return;
    }
    r.encoded_bytes = (uint32_t)total;
    r.is_idr = (uint8_t)is_idr;
    r.slice_count = (uint16_t)slices;
    cf_counter_add(v->counters, CF_C_ENC_FRAMES, 1);
    CMFormatDescriptionRef desc = is_idr ? CMSampleBufferGetFormatDescription(sample) : NULL;
    if (is_idr) {
        cf_counter_add(v->counters, CF_C_IDR_FRAMES, 1);
        const uint8_t *sps = NULL;
        size_t sps_len = 0;
        if (hevc) {
            // VPS, SPS, PPS: general_level_idc is byte 14 of the SPS NAL.
            if (desc && CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(desc, 1, &sps, &sps_len, NULL, NULL) == noErr && sps_len > 14)
                __atomic_store_n(&v->level, sps[14], __ATOMIC_RELAXED);
        } else if (desc && CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, 0, &sps, &sps_len, NULL, NULL) == noErr && sps_len > 3) {
            __atomic_store_n(&v->level, sps[3], __ATOMIC_RELAXED);
        }
    }

    // Claim the socket. busy is published before fd is read; the transport thread clears fd
    // before reading busy, so it never closes a descriptor this callback is writing to.
    __atomic_store_n(&v->video_busy, 1, __ATOMIC_SEQ_CST);
    int fd = __atomic_load_n(&v->video_fd, __ATOMIC_SEQ_CST);
    uint32_t gen = __atomic_load_n(&v->conn_gen, __ATOMIC_SEQ_CST);
    if (gen != v->seen_conn_gen) {
        v->seen_conn_gen = gen;
        v->awaiting_idr = 1;
        v->await_frames = 0;
    }
    // drop-to-next-IDR (congestion_bytes > 0): skip while backlogged, then skip P frames until an
    // IDR (re-requested every 8 skips). frameId is not reset, so the receiver sees no id gap.
    bool skip = false;
    int32_t limit = __atomic_load_n(&v->opt_congestion_bytes, __ATOMIC_RELAXED);
    if (fd >= 0 && !v->awaiting_idr && (limit > 0 || v->congested)) {
        if (limit > 0 && backlogged(v, fd, limit)) {
            v->congested = 1;
            skip = true;
        } else if (v->congested) {
            if (is_idr) {
                v->congested = 0;
            } else {
                if (v->congested == 1) {
                    v->congested = 2;
                    v->await_frames = 0;
                    cf_video_request_idr(v);
                } else if (++v->await_frames % 8 == 0) {
                    cf_video_request_idr(v);
                }
                skip = true;
            }
        }
    }
    if (fd >= 0 && skip) {
        r.flags |= CF_F_AWAIT_IDR;
        cf_counter_add(v->counters, CF_C_CONGEST_SKIP, 1);
    } else if (fd >= 0) {
        if (v->awaiting_idr && !is_idr) {
            // in flight when the client connected; ask again if the forced IDR got lost
            r.flags |= CF_F_AWAIT_IDR;
            cf_counter_add(v->counters, CF_C_AWAIT_SKIP, 1);
            if (++v->await_frames % 8 == 0) cf_video_request_idr(v);
        } else {
            if (v->awaiting_idr) {
                v->awaiting_idr = 0;
                v->next_frame_id = 1;
            }
            uint32_t frame_id = v->next_frame_id;
            v->next_frame_id = frame_id == UINT32_MAX ? 1 : frame_id + 1;

            struct iovec *iov = v->iov;
            int k = 0;
            size_t sum = 0;
            if (__atomic_load_n(&v->opt_sei, __ATOMIC_RELAXED)) {
                size_t sei_len = hevc ? cf_sei_frame_id_hevc(v->sei, frame_id) : cf_sei_frame_id(v->sei, frame_id);
                iov[k++] = (struct iovec){v->sei, sei_len};
                sum += sei_len;
            }
            if (desc) {
                size_t count = 0;
                if (hevc) CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(desc, 0, NULL, NULL, &count, NULL);
                else CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, 0, NULL, NULL, &count, NULL);
                for (size_t i = 0; i < count && i < MAX_PARAM_SETS; i++) {
                    const uint8_t *ps = NULL;
                    size_t ps_len = 0;
                    OSStatus pst = hevc ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(desc, i, &ps, &ps_len, NULL, NULL)
                                        : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(desc, i, &ps, &ps_len, NULL, NULL);
                    if (pst != noErr) continue;
                    iov[k++] = (struct iovec){(void *)cf_start_code, 4};
                    iov[k++] = (struct iovec){(void *)ps, ps_len};
                    sum += 4 + ps_len;
                }
            }
            for (int i = 0; i < n; i++) {
                iov[k++] = (struct iovec){(void *)cf_start_code, 4};
                iov[k++] = (struct iovec){(void *)(p + v->nals[i].offset), v->nals[i].length};
                sum += 4 + v->nals[i].length;
            }
            // The AUD closes this access unit on the receiver the moment it arrives.
            if (__atomic_load_n(&v->opt_aud, __ATOMIC_RELAXED)) {
                if (hevc) {
                    iov[k++] = (struct iovec){(void *)cf_aud_hevc, sizeof cf_aud_hevc};
                    sum += sizeof cf_aud_hevc;
                } else {
                    iov[k++] = (struct iovec){(void *)cf_aud, sizeof cf_aud};
                    sum += sizeof cf_aud;
                }
            }

            r.first_byte = mach_continuous_time();
            int rc = 0;
            if (__atomic_load_n(&v->opt_write_mode, __ATOMIC_RELAXED) == 1) {
                for (int i = 0; i < k && rc == 0;) {
                    int span = (iov[i].iov_base == (void *)cf_start_code && i + 1 < k) ? 2 : 1;
                    rc = write_all(fd, iov + i, span);
                    i += span;
                }
            } else {
                rc = write_all(fd, iov, k);
            }
            r.last_byte = mach_continuous_time();
            if (rc == 0) {
                r.flags |= CF_F_SENT;
                r.frame_id = frame_id;
                r.frame_bytes = (uint32_t)sum;
                cf_counter_add(v->counters, CF_C_VIDEO_FRAMES_SENT, 1);
                cf_counter_add(v->counters, CF_C_VIDEO_BYTES, sum);
                __atomic_store_n(&v->last_sent_ticks, r.last_byte, __ATOMIC_RELAXED);
                if (__atomic_load_n(&v->rebuild_pending, __ATOMIC_RELAXED)) {
                    if (is_idr) {
                        // The new session's first frame (always an IDR after a swap).
                        __atomic_store_n(&v->rebuild_pending, 0, __ATOMIC_RELAXED);
                        __atomic_store_n(&v->rebuild_new_first, r.last_byte, __ATOMIC_RELEASE);
                    } else {
                        // The old session's in-flight frame, flushed by CompleteFrames after the clear.
                        __atomic_store_n(&v->rebuild_old_last, r.last_byte, __ATOMIC_RELAXED);
                    }
                }
            } else {
                r.flags |= CF_F_SEND_FAILED;
                cf_counter_add(v->counters, CF_C_VIDEO_SEND_FAIL, 1);
                int expect = fd;
                if (__atomic_compare_exchange_n(&v->video_fd, &expect, -1, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST))
                    close(fd);
            }
        }
    }
    __atomic_store_n(&v->video_busy, 0, __ATOMIC_RELEASE);
    finish(v, &r);
}


static uint64_t ticks_to_us(const cf_video *v, uint64_t ticks) {
    return (uint64_t)(((unsigned __int128)ticks * v->numer) / ((uint64_t)v->denom * 1000));
}

static uint64_t now_us(const cf_video *v) { return ticks_to_us(v, mach_continuous_time()); }

static int make_listener(uint16_t port, int *err) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        *err = errno;
        return -1;
    }
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = {0};
    a.sin_len = sizeof a;
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(fd, (struct sockaddr *)&a, sizeof a) != 0 || listen(fd, 1) != 0) {
        *err = errno;
        close(fd);
        return -1;
    }
    fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK);
    return fd;
}

static void tune_socket(int fd, bool nonblocking) {
    int one = 1;
    int sndbuf = SOCKET_SNDBUF;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof sndbuf);
    int fl = fcntl(fd, F_GETFL);
    fcntl(fd, F_SETFL, nonblocking ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
}

// -1 fields keep the OS default. SO_NOSIGPIPE and the blocking mode are always applied.
static void apply_sock_opts(cf_video *v, int fd, bool nonblocking) {
    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    int fl = fcntl(fd, F_GETFL);
    fcntl(fd, F_SETFL, nonblocking ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK));
    pthread_mutex_lock(&v->info_lock);
    cf_sock_opts o = v->opts;
    pthread_mutex_unlock(&v->info_lock);
    // data link channels arrive as local socket pairs: TCP-level options do not apply there
    struct sockaddr_storage ss;
    socklen_t sl = sizeof ss;
    bool tcp = getsockname(fd, (struct sockaddr *)&ss, &sl) == 0 && (ss.ss_family == AF_INET || ss.ss_family == AF_INET6);
    struct { int32_t value; int level; int name; } table[9] = {
        {o.nodelay, IPPROTO_TCP, TCP_NODELAY},
        {o.sndbuf, SOL_SOCKET, SO_SNDBUF},
        {o.rcvbuf, SOL_SOCKET, SO_RCVBUF},
        {o.notsent_lowat, IPPROTO_TCP, TCP_NOTSENT_LOWAT},
        {o.service_type, SOL_SOCKET, SO_NET_SERVICE_TYPE},
        {o.keepalive, SOL_SOCKET, SO_KEEPALIVE},
        {o.keepidle, IPPROTO_TCP, TCP_KEEPALIVE},
        {o.keepintvl, IPPROTO_TCP, TCP_KEEPINTVL},
        {o.keepcnt, IPPROTO_TCP, TCP_KEEPCNT},
    };
    for (int i = 0; i < 9; i++) {
        if (table[i].value < 0 || (!tcp && table[i].level == IPPROTO_TCP)) continue;
        int val = table[i].value;
        int rc = setsockopt(fd, table[i].level, table[i].name, &val, sizeof val);
        __atomic_store_n(&v->opt_results[i], rc == 0 ? 0 : errno, __ATOMIC_RELAXED);
    }
}

void cf_transport_set_options(cf_video *v, const cf_sock_opts *opts) {
    pthread_mutex_lock(&v->info_lock);
    v->opts = *opts;
    pthread_mutex_unlock(&v->info_lock);
    __atomic_store_n(&v->opt_congestion_bytes, opts->congestion_bytes, __ATOMIC_RELAXED);
    __atomic_store_n(&v->opt_sei, opts->sei, __ATOMIC_RELAXED);
    __atomic_store_n(&v->opt_aud, opts->aud, __ATOMIC_RELAXED);
    __atomic_store_n(&v->opt_frame_timing, opts->frame_timing, __ATOMIC_RELAXED);
    __atomic_store_n(&v->opt_write_mode, opts->write_mode, __ATOMIC_RELAXED);
    for (int i = 9; i < 14; i++) __atomic_store_n(&v->opt_results[i], 0, __ATOMIC_RELAXED);  // in-app options
    __atomic_store_n(&v->opts_dirty, 1, __ATOMIC_RELEASE);
    wake_transport(v);
}

void cf_transport_option_results(cf_video *v, int32_t results[14]) {
    for (int i = 0; i < 14; i++) results[i] = __atomic_load_n(&v->opt_results[i], __ATOMIC_RELAXED);
}

static uint64_t us_to_abs(uint32_t us) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    return (uint64_t)us * 1000ull * tb.denom / tb.numer;
}

int32_t cf_thread_apply_rt(uint32_t period_us, uint32_t computation_us, uint32_t constraint_us, int preemptible) {
    thread_port_t self = mach_thread_self();
    kern_return_t kr;
    if (period_us == 0 && computation_us == 0 && constraint_us == 0) {
        thread_standard_policy_data_t std = {0};
        kr = thread_policy_set(self, THREAD_STANDARD_POLICY, (thread_policy_t)&std, THREAD_STANDARD_POLICY_COUNT);
    } else {
        thread_time_constraint_policy_data_t p = {
            .period = (uint32_t)us_to_abs(period_us),
            .computation = (uint32_t)us_to_abs(computation_us),
            .constraint = (uint32_t)us_to_abs(constraint_us),
            .preemptible = preemptible ? 1 : 0,
        };
        kr = thread_policy_set(self, THREAD_TIME_CONSTRAINT_POLICY, (thread_policy_t)&p, THREAD_TIME_CONSTRAINT_POLICY_COUNT);
    }
    mach_port_deallocate(mach_task_self(), self);
    return kr;
}

int32_t cf_thread_apply_precedence(int32_t importance) {
    thread_port_t self = mach_thread_self();
    thread_precedence_policy_data_t p = {.importance = importance};
    kern_return_t kr = thread_policy_set(self, THREAD_PRECEDENCE_POLICY, (thread_policy_t)&p, THREAD_PRECEDENCE_POLICY_COUNT);
    mach_port_deallocate(mach_task_self(), self);
    return kr;
}

void cf_transport_set_rt_policy(cf_video *v, uint32_t period_us, uint32_t computation_us, uint32_t constraint_us, int preemptible) {
    __atomic_store_n(&v->rt_period_us, period_us, __ATOMIC_RELAXED);
    __atomic_store_n(&v->rt_computation_us, computation_us, __ATOMIC_RELAXED);
    __atomic_store_n(&v->rt_constraint_us, constraint_us, __ATOMIC_RELAXED);
    __atomic_store_n(&v->rt_preemptible, preemptible, __ATOMIC_RELAXED);
    __atomic_store_n(&v->policy_request, 1, __ATOMIC_RELEASE);
    wake_transport(v);
}

void cf_transport_set_precedence(cf_video *v, int32_t importance) {
    __atomic_store_n(&v->precedence, importance, __ATOMIC_RELAXED);
    __atomic_store_n(&v->policy_request, 2, __ATOMIC_RELEASE);
    wake_transport(v);
}

int32_t cf_transport_policy_result(cf_video *v) { return __atomic_load_n(&v->policy_result, __ATOMIC_RELAXED); }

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

static void evict_video(cf_video *v, int fd) {
    int expect = fd;
    if (!__atomic_compare_exchange_n(&v->video_fd, &expect, -1, false, __ATOMIC_SEQ_CST, __ATOMIC_SEQ_CST)) return;
    while (__atomic_load_n(&v->video_busy, __ATOMIC_SEQ_CST)) sched_yield();
    close(fd);
}

// The PC opens a new channel only after the old one ended (moved or lost), so the new one wins.
static void adopt_video(cf_video *v, int c) {
    int cur = __atomic_load_n(&v->video_fd, __ATOMIC_SEQ_CST);
    if (cur >= 0) evict_video(v, cur);
    apply_sock_opts(v, c, VIDEO_NONBLOCKING);
    // conn_gen is bumped before fd is published: a callback that sees the new fd also sees the
    // new generation, so it never sends a P frame to a client that hasn't had its IDR.
    __atomic_add_fetch(&v->conn_gen, 1, __ATOMIC_SEQ_CST);
    cf_video_request_idr(v);
    __atomic_store_n(&v->video_fd, c, __ATOMIC_SEQ_CST);
    cf_counter_add(v->counters, CF_C_VIDEO_CONNECTS, 1);
}

static void close_side(cf_video *v) {
    if (v->side_fd >= 0) close(v->side_fd);
    v->side_fd = -1;
    v->rx_len = 0;
    v->tx_len = 0;
    __atomic_store_n(&v->side_up, 0, __ATOMIC_RELAXED);
}

// Whole messages or nothing, so a backed-up socket never corrupts the framing.
static bool enqueue(cf_video *v, const uint8_t *msg, size_t len) {
    if (v->tx_len + len > TX_BYTES) {
        cf_counter_add(v->counters, CF_C_SIDE_DROPPED, 1);
        return false;
    }
    memcpy(v->tx + v->tx_len, msg, len);
    v->tx_len += len;
    return true;
}

static void flush(cf_video *v) {
    size_t off = 0;
    while (off < v->tx_len) {
        ssize_t w = send(v->side_fd, v->tx + off, v->tx_len - off, MSG_DONTWAIT);
        if (w > 0) {
            off += (size_t)w;
            continue;
        }
        if (w < 0 && (errno == EAGAIN || errno == EINTR)) break;
        close_side(v);
        return;
    }
    if (off) {
        memmove(v->tx, v->tx + off, v->tx_len - off);
        v->tx_len -= off;
    }
}

static void adopt_side(cf_video *v, int c) {
    if (v->side_fd >= 0) close_side(v);
    tune_socket(c, true);
    v->side_fd = c;
    __atomic_store_n(&v->side_up, 1, __ATOMIC_RELAXED);
    cf_counter_add(v->counters, CF_C_SIDE_CONNECTS, 1);

    uint8_t hello[CF_HELLO_FIXED_SIZE + NAME_MAX_BYTES];
    pthread_mutex_lock(&v->info_lock);
    cf_stream_info info = v->info;
    if (!info.level) info.level = (uint16_t)cf_video_level(v);
    info.slices_progressive = cf_counter_load(v->counters, CF_C_EXTRA_CALLBACKS) > 0;
    size_t len = cf_wire_hello(hello, sizeof hello, &info, v->name, v->name_len);
    v->format_seq_sent = v->format_seq;  // Hello already describes the current format
    pthread_mutex_unlock(&v->info_lock);
    enqueue(v, hello, len);
    // a new client hears the state only when it is not plain streaming
    v->state_seq_sent = __atomic_load_n(&v->state_seq, __ATOMIC_ACQUIRE);
    uint32_t st = __atomic_load_n(&v->stream_state, __ATOMIC_ACQUIRE);
    if (st & 0xFFFF) {
        uint8_t msg[CF_STREAM_STATE_SIZE];
        cf_wire_stream_state(msg, st & 0xFFFF, st >> 16);
        enqueue(v, msg, sizeof msg);
    }
    flush(v);
}

static void announce_state(cf_video *v) {
    uint32_t seq = __atomic_load_n(&v->state_seq, __ATOMIC_ACQUIRE);
    if (seq == v->state_seq_sent) return;
    v->state_seq_sent = seq;
    if (v->side_fd < 0) return;
    uint32_t st = __atomic_load_n(&v->stream_state, __ATOMIC_ACQUIRE);
    uint8_t msg[CF_STREAM_STATE_SIZE];
    cf_wire_stream_state(msg, st & 0xFFFF, st >> 16);
    enqueue(v, msg, sizeof msg);
    flush(v);
}

void cf_transport_set_state(cf_video *v, uint32_t state, uint32_t reason) {
    uint32_t packed = (reason << 16) | (state & 0xFFFF);
    if (__atomic_exchange_n(&v->stream_state, packed, __ATOMIC_ACQ_REL) == packed) return;
    __atomic_add_fetch(&v->state_seq, 1, __ATOMIC_ACQ_REL);
    wake_transport(v);
}

static void handle_rx(cf_video *v, uint64_t t2) {
    size_t off = 0;
    for (;;) {
        uint16_t type = 0;
        int64_t len = cf_wire_frame(v->rx + off, v->rx_len - off, &type);
        if (len == 0) break;
        if (len < 0) {
            cf_counter_add(v->counters, CF_C_SIDE_PROTO_ERR, 1);
            close_side(v);
            return;
        }
        const uint8_t *m = v->rx + off;
        if (type == CF_MSG_CLOCK_PING && len >= CF_CLOCK_PING_SIZE) {
            cf_counter_add(v->counters, CF_C_PINGS, 1);
            uint8_t pong[CF_CLOCK_PONG_SIZE];
            if (v->tx_len) flush(v);
            if (v->side_fd < 0) return;
            uint32_t seq = cf_get32(m + 8);
            uint64_t t1 = cf_get64(m + 16);
            // t3 as late as possible: straight into send() when nothing is queued ahead of it.
            cf_wire_clock_pong(pong, seq, t1, t2, now_us(v));
            if (v->tx_len == 0) {
                ssize_t w = send(v->side_fd, pong, sizeof pong, MSG_DONTWAIT);
                if (w < 0) w = 0;
                if ((size_t)w < sizeof pong) {
                    memcpy(v->tx, pong + w, sizeof pong - (size_t)w);
                    v->tx_len = sizeof pong - (size_t)w;
                }
            } else {
                enqueue(v, pong, sizeof pong);
            }
        } else if (type == CF_MSG_SET_PROFILE && len >= CF_SET_PROFILE_SIZE) {
            uint32_t profile = cf_get32(m + 12);
            cf_counter_add(v->counters, CF_C_PROFILE_REQUESTS, 1);
            if (profile <= CF_STREAM_PROFILE_FORCE_STANDARD) __atomic_store_n(&v->profile_request, (int32_t)profile, __ATOMIC_RELEASE);
        } else if (type == CF_MSG_REQUEST_IDR && len >= CF_REQUEST_IDR_SIZE) {
            uint32_t reason = cf_get32(m + 12);
            cf_counter_add(v->counters, CF_C_IDR_REQ_BASE + (reason <= 3 ? (int32_t)reason : 0), 1);
            cf_video_request_idr(v);
        }
        off += (size_t)len;
    }
    if (off) {
        memmove(v->rx, v->rx + off, v->rx_len - off);
        v->rx_len -= off;
    }
}

static void read_side(cf_video *v) {
    ssize_t got = recv(v->side_fd, v->rx + v->rx_len, RX_BYTES - v->rx_len, MSG_DONTWAIT);
    uint64_t t2 = now_us(v);
    if (got == 0 || (got < 0 && errno != EAGAIN && errno != EINTR)) {
        close_side(v);
        return;
    }
    if (got < 0) return;
    v->rx_len += (size_t)got;
    handle_rx(v, t2);
}

static void drain_timing(cf_video *v) {
    cf_frame_times r;
    // Host-clock PTS -> continuous clock: the offset only moves across device sleep.
    uint64_t abs_now = mach_absolute_time();
    uint64_t cont_now = mach_continuous_time();
    uint64_t offset_us = ticks_to_us(v, cont_now - abs_now);
    while (cf_ring_pop(v->side_ring, &r)) {
        if (v->side_fd < 0) continue;
        cf_frame_timing t = {0};
        t.frame_id = r.frame_id;
        t.is_idr = r.is_idr;
        t.slice_count = r.slice_count > 255 ? 255 : (uint8_t)r.slice_count;
        t.frame_bytes = r.frame_bytes;
        if (r.pts_timescale > 0)
            t.capture_pts_us = (uint64_t)(((__int128)r.pts_value * 1000000) / r.pts_timescale) + offset_us;
        t.capture_callback_us = ticks_to_us(v, r.delegate_entry);
        t.encode_submit_us = ticks_to_us(v, r.encode_submit);
        t.encode_output_us = ticks_to_us(v, r.encode_first_callback);
        t.encode_complete_us = ticks_to_us(v, r.encode_last_callback);
        t.first_byte_send_us = ticks_to_us(v, r.first_byte);
        t.last_byte_send_us = ticks_to_us(v, r.last_byte);
        uint8_t msg[CF_FRAME_TIMING_SIZE];
        cf_wire_frame_timing(msg, &t);
        enqueue(v, msg, sizeof msg);
    }
}

static void announce_format(cf_video *v) {
    pthread_mutex_lock(&v->info_lock);
    if (v->format_seq != v->format_seq_sent) {
        if (v->side_fd >= 0) {
            cf_stream_info info = v->info;
            if (!info.level) info.level = (uint16_t)cf_video_level(v);
            info.slices_progressive = cf_counter_load(v->counters, CF_C_EXTRA_CALLBACKS) > 0;
            uint8_t msg[CF_FORMAT_CHANGE_SIZE];
            cf_wire_format_change(msg, &info);
            enqueue(v, msg, sizeof msg);
            flush(v);
        }
        __atomic_store_n(&v->format_seq_sent, v->format_seq, __ATOMIC_RELEASE);
    }
    pthread_mutex_unlock(&v->info_lock);
}

static void *transport_main(void *arg) {
    cf_video *v = arg;
    pthread_setname_np("com.tetherly.dev.camera.transport");
    if (v->transport_qos) pthread_set_qos_class_self_np((qos_class_t)v->transport_qos, 0);
    for (;;) {
        // channels handed over by the app (cf_transport_adopt); this thread owns the fds from here
        int pv = __atomic_exchange_n(&v->pending_video, -1, __ATOMIC_ACQ_REL);
        if (pv >= 0) adopt_video(v, pv);
        int ps = __atomic_exchange_n(&v->pending_side, -1, __ATOMIC_ACQ_REL);
        if (ps >= 0) adopt_side(v, ps);
        // New socket options apply live to the connected video socket (this thread owns closing it).
        if (__atomic_exchange_n(&v->opts_dirty, 0, __ATOMIC_ACQ_REL)) {
            int cur = __atomic_load_n(&v->video_fd, __ATOMIC_SEQ_CST);
            if (cur >= 0) apply_sock_opts(v, cur, VIDEO_NONBLOCKING);
        }
        // gated in the app: a misconfigured real-time policy gets demoted or starves other work
        uint32_t req = __atomic_exchange_n(&v->policy_request, 0, __ATOMIC_ACQ_REL);
        if (req == 1) {
            v->policy_result = cf_thread_apply_rt(v->rt_period_us, v->rt_computation_us, v->rt_constraint_us, v->rt_preemptible);
        } else if (req == 2) {
            v->policy_result = cf_thread_apply_precedence(v->precedence);
        }
        struct pollfd pf[3];
        int n = 0;
        pf[n++] = (struct pollfd){.fd = v->wake_rd, .events = POLLIN};
        int vfd = __atomic_load_n(&v->video_fd, __ATOMIC_SEQ_CST);
        int vi = -1, si = -1;
        if (vfd >= 0) {
            vi = n;
            pf[n++] = (struct pollfd){.fd = vfd, .events = POLLIN};
        }
        if (v->side_fd >= 0) {
            si = n;
            pf[n++] = (struct pollfd){.fd = v->side_fd, .events = (short)(POLLIN | (v->tx_len ? POLLOUT : 0))};
        }
        // event driven (adopted channels, sideband bytes, wake pipe); 1 ms tick only without a wake pipe
        poll(pf, (nfds_t)n, v->wake_rd >= 0 ? 500 : 1);
        if (pf[0].revents & POLLIN) {
            cf_wake_clear(&v->wake);
            uint8_t drain[64];
            while (read(v->wake_rd, drain, sizeof drain) > 0) {}
        }

        // The receiver never sends on the video channel, so readable means closed (or junk to discard).
        if (vi >= 0 && pf[vi].revents && __atomic_load_n(&v->video_fd, __ATOMIC_SEQ_CST) == vfd) {
            if (peer_alive(vfd)) {
                uint8_t junk[256];
                while (recv(vfd, junk, sizeof junk, MSG_DONTWAIT) > 0) {}
            } else {
                evict_video(v, vfd);
            }
        }
        if (si >= 0 && v->side_fd >= 0 && (pf[si].revents & (POLLIN | POLLHUP | POLLERR))) read_side(v);
        announce_format(v);
        announce_state(v);
        drain_timing(v);
        if (v->side_fd >= 0 && v->tx_len) flush(v);
    }
    return NULL;
}

void cf_transport_set_qos(cf_video *v, uint32_t qos_class) { v->transport_qos = qos_class; }

void cf_video_set_flush(cf_video *v, bool flush) { __atomic_store_n(&v->flush_each_frame, flush ? 1 : 0, __ATOMIC_RELAXED); }

void cf_video_request_thread_rt(cf_video *v, int which, uint32_t period_us, uint32_t computation_us, uint32_t constraint_us, int preemptible) {
    if (which < 0 || which > 1) return;
    v->thr_period[which] = period_us;
    v->thr_computation[which] = computation_us;
    v->thr_constraint[which] = constraint_us;
    v->thr_preemptible[which] = preemptible;
    __atomic_store_n(&v->thr_request[which], 1, __ATOMIC_RELEASE);
}

int32_t cf_video_thread_policy_result(cf_video *v, int which) {
    return (which < 0 || which > 1) ? -1 : __atomic_load_n(&v->thr_result[which], __ATOMIC_RELAXED);
}

static inline void apply_thread_request(cf_video *v, int which) {
    if (__atomic_load_n(&v->thr_request[which], __ATOMIC_RELAXED) && __atomic_exchange_n(&v->thr_request[which], 0, __ATOMIC_ACQ_REL)) {
        int32_t kr = cf_thread_apply_rt(v->thr_period[which], v->thr_computation[which], v->thr_constraint[which], v->thr_preemptible[which]);
        __atomic_store_n(&v->thr_result[which], kr, __ATOMIC_RELAXED);
    }
}

void cf_transport_adopt(cf_video *v, int fd, bool video) {
    int old = __atomic_exchange_n(video ? &v->pending_video : &v->pending_side, fd, __ATOMIC_ACQ_REL);
    if (old >= 0) close(old);  // superseded before the transport thread took it
    wake_transport(v);
}

int cf_transport_start(cf_video *v) {
    pthread_t t;
    int err = pthread_create(&t, NULL, transport_main, v);
    if (err != 0) return err;
    pthread_detach(t);
    return 0;
}

void cf_transport_set_info(cf_video *v, const cf_stream_info *info, const uint8_t *name, uint32_t name_len, bool announce) {
    pthread_mutex_lock(&v->info_lock);
    v->info = *info;
    if (name) {
        v->name_len = name_len > NAME_MAX_BYTES ? NAME_MAX_BYTES : name_len;
        memcpy(v->name, name, v->name_len);
    }
    if (announce) v->format_seq++;
    pthread_mutex_unlock(&v->info_lock);
    if (announce) wake_transport(v);
}

bool cf_transport_announced(cf_video *v) {
    pthread_mutex_lock(&v->info_lock);
    bool done = v->format_seq == v->format_seq_sent;
    pthread_mutex_unlock(&v->info_lock);
    return done;
}


static void *drain_main(void *arg) {
    int fd = (int)(intptr_t)arg;
    static uint8_t sink[1 << 16];
    while (recv(fd, sink, sizeof sink, 0) > 0) {}
    close(fd);
    return NULL;
}

int cf_bench_connect_drain(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return errno;
    struct sockaddr_in a = {0};
    a.sin_len = sizeof a;
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(fd, (struct sockaddr *)&a, sizeof a) != 0) {
        int e = errno;
        close(fd);
        return e;
    }
    pthread_t t;
    int err = pthread_create(&t, NULL, drain_main, (void *)(intptr_t)fd);
    if (err) {
        close(fd);
        return err;
    }
    pthread_detach(t);
    return 0;
}

int cf_bench_bsd_send(uint32_t size, uint32_t count, uint32_t gap_us, bool nonblocking, uint64_t *out_ticks) {
    int err = 0;
    int l = make_listener(0, &err);
    if (l < 0) return err;
    struct sockaddr_in a = {0};
    socklen_t alen = sizeof a;
    getsockname(l, (struct sockaddr *)&a, &alen);
    if ((err = cf_bench_connect_drain(ntohs(a.sin_port))) != 0) {
        close(l);
        return err;
    }
    struct pollfd p = {.fd = l, .events = POLLIN};
    poll(&p, 1, 1000);
    int s = accept(l, NULL, NULL);
    close(l);
    if (s < 0) return errno;
    tune_socket(s, nonblocking);
    uint8_t *payload = malloc(size);
    memset(payload, 0x5A, size);
    for (uint32_t i = 0; i < count; i++) {
        struct iovec iov[2] = {{(void *)cf_start_code, 4}, {payload, size}};
        uint64_t t0 = mach_continuous_time();
        int rc = write_all(s, iov, 2);
        out_ticks[i] = mach_continuous_time() - t0;
        if (rc != 0) {
            err = EIO;
            break;
        }
        if (gap_us) usleep(gap_us);
    }
    free(payload);
    close(s);
    return err;
}
