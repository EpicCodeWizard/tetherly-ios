#ifndef CM_AUDIO_H
#define CM_AUDIO_H

// Capture path (input callback -> packet -> socket) and transport thread, in C: no ARC, no
// allocation, no locks. The only syscall on the audio thread is a non-blocking send() or a
// semaphore signal.

#include <AudioToolbox/AudioToolbox.h>

#include "cm_opus.h"
#include "cm_rt.h"
#include "cm_wire.h"

typedef struct cm_audio cm_audio;

typedef struct {
    uint32_t sample_rate;
    uint8_t channels;
    uint8_t sample_format;  // CM_FMT_*
    uint8_t pad[2];
} cm_format;

cm_audio *cm_audio_create(void);
uint64_t *cm_audio_counters(cm_audio *a);
// Records from the input callback (direct mode) and from the sender thread (handoff mode).
cm_ring *cm_audio_io_ring(cm_audio *a);
cm_ring *cm_audio_sender_ring(cm_audio *a);
cm_byte_ring *cm_audio_recorder_ring(cm_audio *a);

#define CM_SEND_DIRECT 0   // the input callback calls send() itself (non-blocking)
#define CM_SEND_HANDOFF 1  // the input callback queues the packet; a real-time sender thread sends it

// Installs the unit the input callback renders from, or removes it with NULL. Call only while the
// unit is stopped. Bumps the generation, so telemetry restarts its windows.
void cm_audio_install(cm_audio *a, AudioUnit unit, cm_format fmt, int send_mode);
uint64_t cm_audio_generation(cm_audio *a);

// AURenderCallback for kAudioOutputUnitProperty_SetInputCallback. inRefCon must be the cm_audio.
extern const AURenderCallback cm_input_callback;
extern const AURenderCallback cm_silence_callback;

void cm_audio_set_muted(cm_audio *a, bool muted);
// While on, every payload byte is also copied into the recorder ring (dropped if it is full).
void cm_audio_set_recording(cm_audio *a, bool on);
void cm_audio_take_peaks(cm_audio *a, float out[2]);

// Real-time policy for the handoff sender thread (period/computation/constraint in us) and
// whether it joins the audio unit's workgroup. Applied on the next install.
void cm_audio_set_sender_policy(cm_audio *a, uint32_t period_us, uint32_t computation_us, uint32_t constraint_us,
                                bool join_workgroup);
// Last results: thread_policy_set kern_return_t and os_workgroup_join status (-1 = not tried).
void cm_audio_sender_status(cm_audio *a, int32_t *policy, int32_t *workgroup);

// ---- Transport ----

// Starts the transport thread. It has no listeners: the app hands it each connection the data
// link opens (one end of a socketpair the app pumps to the channel), newest first.
int cm_transport_start(cm_audio *a);
// Takes ownership of `fd`; it replaces the current audio or sideband connection.
void cm_transport_adopt_audio(cm_audio *a, int fd);
void cm_transport_adopt_sideband(cm_audio *a, int fd);
// The class of the transport the data link carries the channels on (DataChannel.transport), set
// before each adopt. On low class (Bluetooth) the audio goes out as Opus once the PC's
// CodecRequest says it decodes Opus, and the audio socketpair buffers little, so a slow link
// drops packets instead of queueing seconds of audio.
void cm_transport_set_link_class(cm_audio *a, bool low);

// Socket options. -1 = not set (the OS default applies).
typedef struct {
    int32_t nodelay;        // TCP_NODELAY 0/1
    int32_t sndbuf;         // SO_SNDBUF bytes
    int32_t notsent_lowat;  // TCP_NOTSENT_LOWAT bytes
    int32_t service_type;   // SO_NET_SERVICE_TYPE
    int32_t stats;          // 1 = Stats message once a second on the sideband
    // Whole packets the app may queue behind a socket that is not taking data, in bytes (at most
    // 512 KB). 0 = none: only the rest of a partly written packet waits, newer packets are dropped
    // whole until it is out, so late audio never delays the next buffer.
    int32_t queue_bytes;
} cm_sock_opts;

void cm_transport_set_options(cm_audio *a, const cm_sock_opts *opts);
// Per socket option (nodelay, sndbuf, notsent_lowat, service_type): 0 or errno, -1 not applied yet.
void cm_transport_option_results(cm_audio *a, int32_t results[4]);
// QoS class for the transport thread (qos_class_t raw value; 0 = do not set). Call before start.
void cm_transport_set_qos(cm_audio *a, uint32_t qos_class);

// Updates what Hello reports. With `announce`, a FormatChange goes to a connected sideband client.
void cm_transport_set_info(cm_audio *a, const cm_stream_info *info, const uint8_t *device, uint32_t device_len,
                           const uint8_t *input, uint32_t input_len, bool announce);


bool cm_audio_connected(cm_audio *a);
bool cm_sideband_connected(cm_audio *a);

// ---- Benchmarks (loopback, not the real ports) ----

int cm_bench_send(uint32_t size, uint32_t count, uint32_t gap_us, uint64_t *out_ticks);

#endif
