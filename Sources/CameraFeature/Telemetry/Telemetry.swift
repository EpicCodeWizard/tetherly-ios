import CameraRuntime
import CameraSettings
import CoreMedia
import Foundation
import os

private let log = Logger(subsystem: "com.tetherly.dev", category: "camera.telemetry")

struct StageStats: Sendable {
    var mean = 0.0, p50 = 0.0, p95 = 0.0, p99 = 0.0, p999 = 0.0, max = 0.0  // µs
    var count = 0
    var baselineP95: Double?
    var regressed: Bool { baselineP95.map { p95 > $0 + 200 } ?? false }
}

struct StageReading: Sendable, Identifiable {
    let name: String
    let stats: StageStats
    var id: String { name }
}

struct TelemetrySnapshot: Sendable {
    var tenSecond = ""
    var warmingUp = true
    var framesTotal: UInt64 = 0
    var stages: [StageReading] = []
    var measuredFPS = 0.0
    var dropLate: UInt64 = 0
    var dropOutOfBuffers: UInt64 = 0
    var dropDiscontinuity: UInt64 = 0
    var dropOther: UInt64 = 0
    var ringOverflow: UInt64 = 0

    var videoConnected = false
    var sidebandConnected = false
    var level: UInt32 = 0
    var bitrateMbps = 0.0
    var avgSlices = 0.0
    var encodedFrames: UInt64 = 0
    var idrFrames: UInt64 = 0
    var extraCallbacks: UInt64 = 0
    var maxCallbackSpreadMicros = 0.0
    var encoderDropped: UInt64 = 0
    var encoderErrors: UInt64 = 0
    var submitErrors: UInt64 = 0
    var awaitSkips: UInt64 = 0
    var framesSent: UInt64 = 0
    var sendFailures: UInt64 = 0
    var videoConnects: UInt64 = 0
    var sidebandConnects: UInt64 = 0
    var refused: UInt64 = 0
    var sidebandDropped: UInt64 = 0
    var ringOverflows: UInt64 = 0
    var protocolErrors: UInt64 = 0
    var pings: UInt64 = 0
    var idrRequests: [UInt64] = [0, 0, 0, 0]
}

/// Drains the capture and encode rings at 10 Hz on a utility queue. The frame path never waits on it.
final class TelemetryAggregator: @unchecked Sendable {
    static let warmupFrames: UInt64 = 120
    static let stageNames = [
        "sensor -> delegate", "in delegate (ours)",
        "delegate -> encSubmit", "encSubmit -> 1st out", "1st out -> last out",
        "last out -> 1st byte", "1st byte -> last byte",
        "delegate -> last byte", "sensor -> last byte",
    ]

    private let ring: UnsafeMutablePointer<cf_ring>
    private let stats: UnsafeMutablePointer<cf_ring>
    private let counters: UnsafeMutablePointer<UInt64>
    private let video: OpaquePointer
    private let queue = DispatchQueue(label: "com.tetherly.dev.camera.telemetry", qos: .utility)
    private let ticksToMicros: Double
    private var timer: DispatchSourceTimer?

    // Confined to `queue`.
    private var windows = stageNames.map { _ in RollingWindow(capacity: 1200) }
    private var baselines: [Double?] = stageNames.map { _ in nil }
    private var intervals = RollingWindow(capacity: 240)
    private var slices = RollingWindow(capacity: 120)
    private var bytes: [(pts: Double, bytes: Int)] = []
    private var generation: UInt64 = 0
    private var lastPTS: Double?
    private var postWarmup: UInt64 = 0
    private var collector: Collector?
    private var lastIDRRequests: UInt64 = 0
    private var lastIDRCheck = 0
    // 10-second windows: ISP, encode, enc out -> sent, sensor -> sent (µs).
    private var tenSec: [[Double]] = [[], [], [], []]
    private var tenSecTicks = 0
    private var tenSecCounters: (skips: UInt64, waits: UInt64) = (0, 0)
    private var tenSecRate = RateCheck.Window()
    private var tenSecStart = DispatchTime.now()
    private(set) var lastTenSec = ""
    private let lockedFPS: @Sendable () -> Double
    private var statTicks = 0
    private var lastStages: [StageReading] = []

    private struct Collector {
        let generation: UInt64
        let count: Int
        var samples: [cf_frame_times] = []
        let done: @Sendable ([cf_frame_times]) -> Void
    }

    init(engine: CaptureEngine) {
        ring = engine.ring
        counters = engine.counters
        video = engine.video
        stats = cf_video_stats_ring(engine.video)
        lockedFPS = { [weak engine] in engine?.lockedFPS ?? 0 }
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksToMicros = Double(tb.numer) / Double(tb.denom) / 1000
    }

    func start(publish: @escaping @Sendable (TelemetrySnapshot) -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100), leeway: .milliseconds(20))
        timer.setEventHandler { [unowned self] in publish(self.drain()) }
        timer.resume()
        self.timer = timer
    }

    func collect(generation: UInt64, count: Int, done: @escaping @Sendable ([cf_frame_times]) -> Void) {
        queue.async { self.collector = Collector(generation: generation, count: count, done: done) }
    }

    private func drain() -> TelemetrySnapshot {
        // PTS is on the host (absolute) clock; everything else is continuous ticks.
        let offset = Int64(bitPattern: mach_continuous_time() &- mach_absolute_time())
        var t = cf_frame_times()
        while cf_ring_pop(ring, &t) {
            if t.generation != generation {
                generation = t.generation
                reset()
            }
            guard t.seq >= Self.warmupFrames else { continue }
            postWarmup += 1
            let sensor = ptsTicks(t, offset)
            windows[0].add(micros(sensor, t.delegate_entry))
            tenSec[0].append(micros(sensor, t.delegate_entry))
            windows[1].add(micros(t.delegate_entry, t.delegate_exit))
            let pts = Double(t.pts_value) / Double(t.pts_timescale)
            if let last = lastPTS, pts > last { intervals.add(pts - last) }
            lastPTS = pts
        }
        while cf_ring_pop(stats, &t) {
            guard t.generation == generation, t.seq >= Self.warmupFrames else { continue }
            let ok = t.flags & UInt8(CF_F_ENC_ERROR | CF_F_ENC_DROPPED) == 0
            if ok {
                windows[2].add(micros(t.delegate_entry, t.encode_submit))
                windows[3].add(micros(t.encode_submit, t.encode_first_callback))
                tenSec[1].append(micros(t.encode_submit, t.encode_first_callback))
                windows[4].add(micros(t.encode_first_callback, t.encode_last_callback))
                slices.add(Double(t.slice_count))
                bytes.append((Double(t.pts_value) / Double(t.pts_timescale), Int(t.encoded_bytes)))
            }
            if t.flags & UInt8(CF_F_SENT) != 0 {
                windows[5].add(micros(t.encode_last_callback, t.first_byte))
                windows[6].add(micros(t.first_byte, t.last_byte))
                windows[7].add(micros(t.delegate_entry, t.last_byte))
                windows[8].add(micros(ptsTicks(t, offset), t.last_byte))
                tenSec[2].append(micros(t.encode_first_callback, t.last_byte))
                tenSec[3].append(micros(ptsTicks(t, offset), t.last_byte))
            }
            if var c = collector, c.generation == t.generation {
                c.samples.append(t)
                if c.samples.count >= c.count {
                    collector = nil
                    c.done(c.samples)
                } else {
                    collector = c
                }
            }
        }
        if let latest = bytes.last?.pts { bytes.removeAll { $0.pts < latest - 1.0 } }

        tenSecTicks += 1
        if tenSecTicks >= 100 {
            tenSecTicks = 0
            func fmt(_ v: [Double]) -> String {
                guard let s = RollingWindow.stats(v) else { return "-" }
                return String(format: "%.0f/%.0f/%.0f/%.0f", s.p50, s.p95, s.p99, s.max)
            }
            let skips = load(CF_C_CONGEST_SKIP), waits = load(CF_C_SEND_WAITS)
            let now = DispatchTime.now()
            let secs = Double(now.uptimeNanoseconds - tenSecStart.uptimeNanoseconds) / 1e9
            let cur = rateWindow()
            let d = RateCheck.Window(frames: cur.frames &- tenSecRate.frames, dropLate: cur.dropLate &- tenSecRate.dropLate,
                                     dropOutOfBuffers: cur.dropOutOfBuffers &- tenSecRate.dropOutOfBuffers,
                                     dropDiscontinuity: cur.dropDiscontinuity &- tenSecRate.dropDiscontinuity,
                                     dropOther: cur.dropOther &- tenSecRate.dropOther,
                                     inflightSkips: cur.inflightSkips &- tenSecRate.inflightSkips, relocks: cur.relocks &- tenSecRate.relocks)
            // The first window and one that starts before the camera delivered anything say nothing.
            let comparable = tenSecRate.frames > 0 && d.frames > 0
            tenSecRate = cur
            tenSecStart = now
            let locked = lockedFPS()
            lastTenSec = "isp \(fmt(tenSec[0])) | enc \(fmt(tenSec[1])) | out→sent \(fmt(tenSec[2])) | sensor→sent \(fmt(tenSec[3])) µs p50/p95/p99/max"
                + " | skips +\(skips - tenSecCounters.skips) waits +\(waits - tenSecCounters.waits) queueMax \(load(CF_C_QUEUE_MAX)) B"
                + String(format: " | fps %.2f of %.0f, drops late +%llu buffers +%llu disc +%llu other +%llu, inflightSkip +%llu, relock +%llu",
                         RateCheck.fps(d, seconds: secs), locked, d.dropLate, d.dropOutOfBuffers, d.dropDiscontinuity, d.dropOther, d.inflightSkips, d.relocks)
                + " | lowPower \(ProcessInfo.processInfo.isLowPowerModeEnabled) thermal \(ProcessInfo.processInfo.thermalState.name)"
            tenSecCounters = (skips, waits)
            tenSec = [[], [], [], []]
            bootCheckpoint("STATS10 " + lastTenSec)
            if comparable, let why = RateCheck.shortfall(d, seconds: secs, expected: locked) { bootCheckpoint("RATE " + why) }
        }

        var snap = TelemetrySnapshot()
        snap.tenSecond = lastTenSec
        snap.warmingUp = postWarmup == 0
        snap.framesTotal = load(CF_C_FRAMES)
        snap.dropLate = load(CF_C_DROP_LATE)
        snap.dropOutOfBuffers = load(CF_C_DROP_OUT_OF_BUFFERS)
        snap.dropDiscontinuity = load(CF_C_DROP_DISCONTINUITY)
        snap.dropOther = load(CF_C_DROP_OTHER)
        snap.ringOverflow = load(CF_C_RING_OVERFLOW)
        if let mean = intervals.stats()?.mean, mean > 0 { snap.measuredFPS = 1 / mean }

        snap.videoConnected = cf_video_connected(video)
        snap.sidebandConnected = cf_sideband_connected(video)
        snap.level = cf_video_level(video)
        if bytes.count > 1, let first = bytes.first, let last = bytes.last, last.pts > first.pts {
            let total = bytes.dropFirst().reduce(0) { $0 + $1.bytes }
            snap.bitrateMbps = Double(total) * 8 / (last.pts - first.pts) / 1_000_000
        }
        snap.avgSlices = slices.stats()?.mean ?? 0
        snap.encodedFrames = load(CF_C_ENC_FRAMES)
        snap.idrFrames = load(CF_C_IDR_FRAMES)
        snap.extraCallbacks = load(CF_C_EXTRA_CALLBACKS)
        snap.maxCallbackSpreadMicros = Double(load(CF_C_MAX_CB_SPREAD)) * ticksToMicros
        snap.encoderDropped = load(CF_C_ENC_DROPPED)
        snap.encoderErrors = load(CF_C_ENC_ERROR)
        snap.submitErrors = load(CF_C_ENC_SUBMIT_ERR)
        snap.awaitSkips = load(CF_C_AWAIT_SKIP)
        snap.framesSent = load(CF_C_VIDEO_FRAMES_SENT)
        snap.sendFailures = load(CF_C_VIDEO_SEND_FAIL)
        snap.videoConnects = load(CF_C_VIDEO_CONNECTS)
        snap.sidebandConnects = load(CF_C_SIDE_CONNECTS)
        snap.refused = load(CF_C_VIDEO_REFUSED) + load(CF_C_SIDE_REFUSED)
        snap.sidebandDropped = load(CF_C_SIDE_DROPPED)
        snap.ringOverflows = load(CF_C_SIDE_RING_OVERFLOW) + load(CF_C_STATS_RING_OVERFLOW)
        snap.protocolErrors = load(CF_C_SIDE_PROTO_ERR)
        snap.pings = load(CF_C_PINGS)
        snap.idrRequests = (0..<4).map { load(CF_C_IDR_REQ_BASE + Int32($0)) }

        // more than one IDR request a second is a real problem: report it, never throttle
        lastIDRCheck += 1
        if lastIDRCheck >= 10 {
            lastIDRCheck = 0
            let total = snap.idrRequests.reduce(0, +)
            if total - lastIDRRequests > 1 {
                log.warning("receiver requested \(total - self.lastIDRRequests, privacy: .public) IDRs in 1 s (by reason \(snap.idrRequests, privacy: .public))")
            }
            lastIDRRequests = total
        }

        statTicks += 1
        if statTicks >= 10 || lastStages.isEmpty {
            statTicks = 0
            lastStages = []
            for i in windows.indices {
                guard var st = windows[i].stats() else { continue }
                // Baseline is the first full window after warm-up; later p95s are compared to it.
                if baselines[i] == nil, windows[i].isFull { baselines[i] = st.p95 }
                st.baselineP95 = baselines[i]
                lastStages.append(StageReading(name: Self.stageNames[i], stats: st))
            }
        }
        snap.stages = lastStages
        return snap
    }

    private func load(_ idx: Int32) -> UInt64 { cf_counter_load(counters, idx) }

    private func rateWindow() -> RateCheck.Window {
        RateCheck.Window(frames: load(CF_C_FRAMES), dropLate: load(CF_C_DROP_LATE), dropOutOfBuffers: load(CF_C_DROP_OUT_OF_BUFFERS),
                         dropDiscontinuity: load(CF_C_DROP_DISCONTINUITY), dropOther: load(CF_C_DROP_OTHER),
                         inflightSkips: load(CF_C_INFLIGHT_SKIP), relocks: load(CF_C_DURATION_RELOCKS))
    }

    private func ptsTicks(_ t: cf_frame_times, _ offset: Int64) -> UInt64 {
        let abs = CMClockConvertHostTimeToSystemUnits(CMTime(value: t.pts_value, timescale: t.pts_timescale))
        return UInt64(bitPattern: Int64(bitPattern: abs) &+ offset)
    }

    private func reset() {
        for i in windows.indices { windows[i].reset() }
        baselines = baselines.map { _ in nil }
        lastStages = []
        intervals.reset()
        slices.reset()
        bytes.removeAll()
        lastPTS = nil
        postWarmup = 0
    }

    private func micros(_ a: UInt64, _ b: UInt64) -> Double {
        b >= a ? Double(b - a) * ticksToMicros : -Double(a - b) * ticksToMicros
    }
}

struct RollingWindow {
    private var buf: [Double]
    private var next = 0
    private(set) var count = 0

    init(capacity: Int) { buf = Array(repeating: 0, count: capacity) }

    var isFull: Bool { count == buf.count }

    mutating func add(_ v: Double) {
        buf[next] = v
        next = (next + 1) % buf.count
        count = min(count + 1, buf.count)
    }

    mutating func reset() {
        next = 0
        count = 0
    }

    func stats() -> StageStats? {
        guard count > 0 else { return nil }
        return Self.stats(Array(buf[0..<count]))
    }

    static func stats(_ values: [Double]) -> StageStats? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        func q(_ p: Double) -> Double { s[Swift.max(0, Swift.min(s.count - 1, Int((p * Double(s.count)).rounded(.up)) - 1))] }
        return StageStats(
            mean: s.reduce(0, +) / Double(s.count),
            p50: q(0.5), p95: q(0.95), p99: q(0.99), p999: q(0.999),
            max: s[s.count - 1], count: s.count
        )
    }
}
