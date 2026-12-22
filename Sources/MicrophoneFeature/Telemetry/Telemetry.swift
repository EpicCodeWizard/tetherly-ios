import MicrophoneRuntime
import Foundation
import os

private let log = Logger(subsystem: "com.tetherly.dev", category: "microphone.telemetry")

struct StageStats: Sendable {
    var p50 = 0.0, p95 = 0.0, p99 = 0.0, max = 0.0  // µs
}

struct TelemetrySnapshot: Sendable {
    var tenSecond = ""
    var warmingUp = true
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
}

/// Drains the capture and sender rings at 10 Hz on a utility queue. The audio thread never waits on it.
final class TelemetryAggregator: @unchecked Sendable {
    static let warmupBuffers: UInt64 = 200
    private let io: UnsafeMutablePointer<cm_ring>
    private let sender: UnsafeMutablePointer<cm_ring>
    private let counters: UnsafeMutablePointer<UInt64>
    private let rt: OpaquePointer
    private let queue = DispatchQueue(label: "com.tetherly.dev.microphone.telemetry", qos: .utility)
    private let ticksToMicros: Double
    private var timer: DispatchSourceTimer?

    // Confined to `queue`.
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
        if lastEntry != 0, t.flags & UInt32(CM_T_HANDOFF) == 0 {
            tenSec[2].append(micros(lastEntry, t.entry))
        }
        if t.flags & UInt32(CM_T_SENT | CM_T_SPILLED) != 0, t.send_done != 0 {
            tenSec[1].append(micros(t.entry, t.send_done))
            if t.host_time != 0 { tenSec[0].append(micros(adc, t.send_done)) }
        }
    }

    private func load(_ idx: Int32) -> UInt64 { cm_counter_load(counters, idx) }

    private func reset() {
        postWarmup = 0
        lastEntry = 0
    }

    private func micros(_ a: UInt64, _ b: UInt64) -> Double {
        b >= a ? Double(b - a) * ticksToMicros : -Double(a - b) * ticksToMicros
    }
}

enum RollingWindow {
    static func stats(_ values: [Double]) -> StageStats? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        func q(_ p: Double) -> Double { s[Swift.max(0, Swift.min(s.count - 1, Int((p * Double(s.count)).rounded(.up)) - 1))] }
        return StageStats(p50: q(0.5), p95: q(0.95), p99: q(0.99), max: s[s.count - 1])
    }
}
