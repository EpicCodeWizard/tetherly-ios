#ifndef CF_STREAM_H
#define CF_STREAM_H

// Per-frame path (capture -> encode -> Annex-B -> socket) and the transport thread,
// in C so it runs with no ARC, no allocation and no locks.

#include <CoreMedia/CoreMedia.h>
#include <VideoToolbox/VideoToolbox.h>

#include "camerafy_rt.h"
#include "cf_wire.h"

typedef struct cf_video cf_video;

cf_video *cf_video_create(cf_ring *capture_ring, uint64_t *counters);
cf_ring *cf_video_stats_ring(cf_video *v);
uint64_t *cf_video_counters(cf_video *v);

// Capture delegate queue only. width/height: the size the session was built for.
void cf_video_set_session(cf_video *v, VTCompressionSessionRef session, uint32_t width, uint32_t height);

void cf_video_mismatch(cf_video *v, uint32_t *width, uint32_t *height, uint64_t *frames);

// Rebuild gap in continuous ticks (old last sent, new first IDR sent); true once per rebuild.
bool cf_video_take_rebuild(cf_video *v, uint64_t *old_last, uint64_t *new_first);

void cf_video_idle_frames(cf_video *v, uint32_t *width, uint32_t *height, uint64_t *frames);

// Codec of the next session. Capture delegate queue, while no session is installed.
void cf_video_set_codec(cf_video *v, uint16_t codec);

// Sensor-120 decimation: skip frames less than `us` after the last encoded one. 0 = off. Any thread.
void cf_video_set_min_interval(cf_video *v, uint32_t us);

// At most `n` frames in the encoder (CF_C_INFLIGHT_SKIP beyond that). 0 = no limit. Any thread.
void cf_video_set_max_inflight(cf_video *v, uint32_t n);

// The last SetProfile value the computer sent (CF_STREAM_PROFILE_*), once. Any thread.
bool cf_transport_take_profile_request(cf_video *v, uint32_t *profile);

void cf_video_on_frame(cf_video *v, CMSampleBufferRef sample);

// VTCompressionOutputCallback. outputCallbackRefCon must be the cf_video.
extern const VTCompressionOutputCallback cf_vt_output_callback;

// sourceFrameRefcon for warm-up frames: the output callback ignores them.
static inline void *cf_warmup_refcon(void) { return (void *)UINTPTR_MAX; }

// Forces an IDR on the next submitted frame. Safe from any thread.
void cf_video_request_idr(cf_video *v);

// Starts the transport thread. Channels arrive through cf_transport_adopt.
int cf_transport_start(cf_video *v);

// Hands over one end of a local socket pair carrying a data link "camera" channel: the video
// (realtime) or the sideband (interactive). It replaces the current one. Any thread.
void cf_transport_adopt(cf_video *v, int fd, bool video);

// -1 means "not set" (OS default). The app sets the shipped values explicitly.
typedef struct cf_sock_opts {
    int32_t nodelay;          // TCP_NODELAY 0/1
    int32_t sndbuf;           // SO_SNDBUF bytes
    int32_t rcvbuf;           // SO_RCVBUF bytes
    int32_t notsent_lowat;    // TCP_NOTSENT_LOWAT bytes
    int32_t service_type;     // SO_NET_SERVICE_TYPE (NET_SERVICE_TYPE_*)
    int32_t keepalive;        // SO_KEEPALIVE 0/1
    int32_t keepidle;         // TCP_KEEPALIVE seconds
    int32_t keepintvl;        // TCP_KEEPINTVL seconds
    int32_t keepcnt;          // TCP_KEEPCNT
    int32_t write_mode;       // 0 = one writev per AU (shipped), 1 = one write per NAL
    int32_t congestion_bytes; // >0: skip a frame when the socket backlog exceeds this, resync on IDR
    int32_t sei;              // 1 = frameId SEI (shipped), 0 = omit (receiver may misparse)
    int32_t aud;              // 1 = AUD after slices (shipped), 0 = omit (receiver may misparse)
    int32_t frame_timing;     // 1 = FrameTiming on the sideband (shipped), 0 = off
} cf_sock_opts;

// Applies to the next connection and, where possible, the current one. `results`: 14 ints, 0 or errno.
void cf_transport_set_options(cf_video *v, const cf_sock_opts *opts);
void cf_transport_option_results(cf_video *v, int32_t results[14]);

// Transport thread RT policy, applied by the thread on its next loop. Times in us; all 0 reverts;
// precedence >= 0 applies THREAD_PRECEDENCE_POLICY instead.
void cf_transport_set_rt_policy(cf_video *v, uint32_t period_us, uint32_t computation_us, uint32_t constraint_us, int preemptible);
void cf_transport_set_precedence(cf_video *v, int32_t importance);
int32_t cf_transport_policy_result(cf_video *v);  // kern_return_t of the last apply, -1 if none

// Applies the policy to the calling thread (capture delegate, encoder callback). Returns kern_return_t.
int32_t cf_thread_apply_rt(uint32_t period_us, uint32_t computation_us, uint32_t constraint_us, int preemptible);
int32_t cf_thread_apply_precedence(int32_t importance);

// qos_class_t raw value, 0 = do not set. Call before cf_transport_start.
void cf_transport_set_qos(cf_video *v, uint32_t qos_class);

void cf_video_set_flush(cf_video *v, bool flush);

// RT/precedence requests for the capture delegate (0) and encoder callback (1) threads; applied on their next frame.
void cf_video_request_thread_rt(cf_video *v, int which, uint32_t period_us, uint32_t computation_us, uint32_t constraint_us, int preemptible);
int32_t cf_video_thread_policy_result(cf_video *v, int which);

// With `announce`, a FormatChange goes to a connected sideband client; see cf_transport_announced.
void cf_transport_set_info(cf_video *v, const cf_stream_info *info, const uint8_t *name, uint32_t name_len,
                           bool announce);
bool cf_transport_announced(cf_video *v);

// CF_STREAM_STATE_* and CF_PAUSE_REASON_*; a StreamState goes to the computer on each change. Any thread.
void cf_transport_set_state(cf_video *v, uint32_t state, uint32_t reason);

bool cf_video_connected(cf_video *v);
bool cf_sideband_connected(cf_video *v);
uint32_t cf_video_level(cf_video *v);

// ---- Transport benchmark (loopback, not the real ports) ----

int cf_bench_bsd_send(uint32_t size, uint32_t count, uint32_t gap_us, bool nonblocking, uint64_t *out_ticks);

int cf_bench_connect_drain(uint16_t port);

#endif
