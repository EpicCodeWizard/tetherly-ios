import MicrophoneRuntime
import Foundation
import os

private let log = Logger(subsystem: "com.tetherly.dev", category: "microphone.telemetry")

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
    var stages: [StageReading] = []
    var callbacks: UInt64 = 0
    var buffersPerSecond = 0.0
    var minFrames: UInt64 = 0
    var maxFrames: UInt64 = 0
    var renderErrors: UInt64 = 0
    var discontinuities: UInt64 = 0
    var audioConnected = false
    var sidebandConnected = false
    var packetsSent: UInt64 = 0
    var kbps = 0.0
    var dropped: UInt64 = 0
    var spills: UInt64 = 0
    var unsent: UInt64 = 0
    var sendErrors: UInt64 = 0
    var handoffOverflows: UInt64 = 0
    var ringOverflows: UInt64 = 0
    var audioConnects: UInt64 = 0
    var sidebandConnects: UInt64 = 0
    var refused: UInt64 = 0
    var sidebandDropped: UInt64 = 0
    var protocolErrors: UInt64 = 0
    var pings: UInt64 = 0
    var interruptions: UInt64 = 0
    var routeChanges: UInt64 = 0
    var recordingDropped: UInt64 = 0
}

/// Drains the capture and sender rings at 10 Hz on a utility queue. The audio thread never waits on it.
final class TelemetryAggregator: @unchecked Sendable {
    static let warmupBuffers: UInt64 = 200
    static let stageNames = [
        "ADC -> callback", "in callback (render)", "render -> send", "send()",
        "callback -> sent", "ADC -> sent", "callback interval",
    ]

    private let io: UnsafeMutablePointer<cm_ring>
    private let sender: UnsafeMutablePointer<cm_ring>
    private let counters: UnsafeMutablePointer<UInt64>
    private let rt: OpaquePointer
    private let queue = DispatchQueue(label: "com.tetherly.dev.microphone.telemetry", qos: .utility)
    private let ticksToMicros: Double
    private var timer: DispatchSourceTimer?

    // Confined to `queue`.
    private var windows = stageNames.map { _ in RollingWindow(capacity: 4000) }
    private var baselines: [Double?] = stageNames.map { _ in nil }
    private var generation: UInt64 = 0
    private var lastEntry: UInt64 = 0
    private var postWarmup: UInt64 = 0
    private var lastCallbacks: UInt64 = 0
    private var lastBytes: UInt64 = 0
    private var rateTicks = 0
    private var rate = (bps: 0.0, kbps: 0.0)
    private var tenSec: [[Double]] = [[], [], []]
    private var tenSecTicks = 0
    private(set) var lastTenSec = ""
    private var collector: (count: Int, samples: [cm_packet_times], done: @Sendable ([cm_packet_times]) -> Void)?
    private var stagesLive = false
    private var stageTicks = 0
    private var lastStages: [StageReading] = []

    init(engine: AudioEngine) {
        rt = engine.rt
        counters = engine.counters
        io = cm_audio_io_ring(engine.rt)
        sender = cm_audio_sender_ring(engine.rt)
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

    func collect(count: Int, done: @escaping @Sendable ([cm_packet_times]) -> Void) {
        queue.async { self.collector = (count, [], done) }
    }

    func setStagesLive(_ on: Bool) { queue.async { self.stagesLive = on } }

    func resetWindows() { queue.async { self.reset() } }

    private func drain() -> TelemetrySnapshot {
        // Host time is on the absolute clock; everything else is continuous ticks.
        let offset = mach_continuous_time() &- mach_absolute_time()
        var t = cm_packet_times()
        while cm_ring_pop(io, &t) { account(t, offset) }
        while cm_ring_pop(sender, &t) { account(t, offset) }

        tenSecTicks += 1
        if tenSecTicks >= 100 {
            tenSecTicks = 0
            func fmt(_ v: [Double]) -> String {
                guard let s = RollingWindow.stats(v) else { return "-" }
                return String(format: "%.0f/%.0f/%.0f/%.0f", s.p50, s.p95, s.p99, s.max)
            }
            lastTenSec = "ADC->sent \(fmt(tenSec[0])) | cb->sent \(fmt(tenSec[1])) | interval \(fmt(tenSec[2])) µs p50/p95/p99/max"
                + " | dropped \(load(CM_C_DROPPED)) spills \(load(CM_C_SPILLS)) | thermal \(ProcessInfo.processInfo.thermalState.name)"
            tenSec = [[], [], []]
            bootCheckpoint("STATS10 " + lastTenSec)
        }
        rateTicks += 1
        if rateTicks >= 10 {
            rateTicks = 0
            let cb = load(CM_C_CALLBACKS), bytes = load(CM_C_BYTES_SENT)
            rate = (Double(cb &- lastCallbacks), Double(bytes &- lastBytes) * 8 / 1000)
            lastCallbacks = cb
            lastBytes = bytes
        }

        var snap = TelemetrySnapshot()
        snap.tenSecond = lastTenSec
        snap.warmingUp = postWarmup == 0
        snap.callbacks = load(CM_C_CALLBACKS)
        snap.buffersPerSecond = rate.bps
        snap.kbps = rate.kbps
        let mn = load(CM_C_MIN_FRAMES)
        snap.minFrames = mn == UInt64.max ? 0 : mn
        snap.maxFrames = load(CM_C_MAX_FRAMES)
        snap.renderErrors = load(CM_C_RENDER_ERR)
        snap.discontinuities = load(CM_C_DISCONT)
        snap.audioConnected = cm_audio_connected(rt)
        snap.sidebandConnected = cm_sideband_connected(rt)
        snap.packetsSent = load(CM_C_PACKETS_SENT)
        snap.dropped = load(CM_C_DROPPED)
        snap.spills = load(CM_C_SPILLS)
        snap.unsent = load(CM_C_UNSENT)
        snap.sendErrors = load(CM_C_SEND_ERR)
        snap.handoffOverflows = load(CM_C_HANDOFF_OVF)
        snap.ringOverflows = load(CM_C_RING_OVERFLOW)
        snap.audioConnects = load(CM_C_AUDIO_CONNECTS)
        snap.sidebandConnects = load(CM_C_SIDE_CONNECTS)
        snap.refused = load(CM_C_AUDIO_REFUSED) + load(CM_C_SIDE_REFUSED)
        snap.sidebandDropped = load(CM_C_SIDE_DROPPED)
        snap.protocolErrors = load(CM_C_PROTO_ERR)
        snap.pings = load(CM_C_PINGS)
        snap.interruptions = load(CM_C_INTERRUPTIONS)
        snap.routeChanges = load(CM_C_ROUTE_CHANGES)
        snap.recordingDropped = load(CM_C_REC_DROPPED)
        // sorting seven 4000-sample windows is the costliest work off the audio thread: every tick
        // only while the HUD shows the table, otherwise once a second
        stageTicks += 1
        if stagesLive || stageTicks >= 10 {
            stageTicks = 0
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

    private func account(_ t: cm_packet_times, _ offset: UInt64) {
        if t.generation != generation {
            generation = t.generation
            reset()
        }
        defer { lastEntry = t.entry }
        guard t.index >= Self.warmupBuffers, t.flags & UInt32(CM_T_RENDER_ERR) == 0 else { return }
        postWarmup += 1
        let adc = t.host_time &+ offset
        if t.host_time != 0 { windows[0].add(micros(adc, t.entry)) }
        windows[1].add(micros(t.entry, t.rendered))
        if lastEntry != 0, t.flags & UInt32(CM_T_HANDOFF) == 0 {
            let iv = micros(lastEntry, t.entry)
            windows[6].add(iv)
            tenSec[2].append(iv)
        }
        if t.flags & UInt32(CM_T_SENT | CM_T_SPILLED) != 0, t.send_done != 0 {
            windows[2].add(micros(t.rendered, t.send_start))
            windows[3].add(micros(t.send_start, t.send_done))
            windows[4].add(micros(t.entry, t.send_done))
            tenSec[1].append(micros(t.entry, t.send_done))
            if t.host_time != 0 {
                windows[5].add(micros(adc, t.send_done))
                tenSec[0].append(micros(adc, t.send_done))
            }
        }
        if var c = collector {
            c.samples.append(t)
            if c.samples.count >= c.count {
                collector = nil
                c.done(c.samples)
            } else {
                collector = c
            }
        }
    }

    private func load(_ idx: Int32) -> UInt64 { cm_counter_load(counters, idx) }

    private func reset() {
        for i in windows.indices { windows[i].reset() }
        baselines = baselines.map { _ in nil }
        lastStages = []
        postWarmup = 0
        lastEntry = 0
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
        return StageStats(mean: s.reduce(0, +) / Double(s.count), p50: q(0.5), p95: q(0.95), p99: q(0.99), p999: q(0.999),
                          max: s[s.count - 1], count: s.count)
    }
}
