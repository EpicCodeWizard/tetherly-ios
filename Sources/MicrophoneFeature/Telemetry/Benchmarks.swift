import MicrophoneRuntime
import Foundation

enum Benchmarks {
    private static var ticksToMicros: Double {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1000
    }

    private static func collect(_ aggregator: TelemetryAggregator, _ count: Int, timeout: Double) -> [cm_packet_times] {
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var samples: [cm_packet_times] = [] }
        let box = Box()
        aggregator.collect(count: count) { s in
            box.samples = s
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
        return box.samples
    }

    private static func fmt(_ v: [Double]) -> String {
        guard let s = RollingWindow.stats(v) else { return "-" }
        return String(format: "p50 %.0f p99 %.0f max %.0f", s.p50, s.p99, s.max)
    }

    static func runBufferLadder(engine: AudioEngine, aggregator: TelemetryAggregator, status: @escaping @Sendable (String) -> Void) -> String {
        var lines = ["BUFFER LADDER (preferred -> granted; callback interval, ADC -> sent and send() in µs)"]
        let k = ticksToMicros
        for want in [0.0005, 0.001, 0.0015, 0.002, 0.003, 0.005, 0.01, 0.02] {
            status(String(format: "buffer ladder %.1f ms", want * 1000))
            let (granted, frames, running) = engine.queue.sync { () -> (Double, Int, Bool) in
                engine.ioOverride = want
                engine.restart(reason: "buffer ladder")
                return (engine.state.ioBuffer, engine.state.ioFrames, engine.state.running)
            }
            guard running else {
                lines.append(String(format: "%.2f ms: capture did not start", want * 1000))
                continue
            }
            let samples = collect(aggregator, 300, timeout: 12)
            var intervals: [Double] = [], adc: [Double] = [], send: [Double] = []
            var sizes = Set<UInt32>()
            let offset = mach_continuous_time() &- mach_absolute_time()
            for (i, t) in samples.enumerated() {
                sizes.insert(t.frames)
                if i > 0 { intervals.append(Double(t.entry &- samples[i - 1].entry) * k) }
                if t.send_done != 0 {
                    send.append(Double(t.send_done &- t.send_start) * k)
                    if t.host_time != 0 { adc.append(Double(Int64(bitPattern: t.send_done &- (t.host_time &+ offset))) * k) }
                }
            }
            lines.append(String(format: "%.2f ms -> %.2f ms (%d frames, buffers of %@) | interval %@ | ADC->sent %@ | send() %@",
                                want * 1000, granted * 1000, frames, sizes.sorted().map(String.init).joined(separator: "/"),
                                fmt(intervals), adc.isEmpty ? "no computer" : fmt(adc), send.isEmpty ? "-" : fmt(send)))
        }
        engine.queue.sync {
            engine.ioOverride = nil
            engine.restart(reason: "buffer ladder done")
        }
        return lines.joined(separator: "\n")
    }

    static func runTransport(status: @escaping @Sendable (String) -> Void) -> String {
        var lines = ["TRANSPORT BENCH (loopback, non-blocking send of one packet, µs)"]
        let k = ticksToMicros
        for (label, size, gap) in [("128 f32 mono", 64 + 128 * 4, UInt32(2667)), ("256 f32 mono", 64 + 256 * 4, UInt32(5333)),
                                   ("480 f32 stereo", 64 + 480 * 8, UInt32(10000)), ("1024 s32 stereo", 64 + 1024 * 8, UInt32(21333))] {
            status("transport bench \(label)")
            var ticks = [UInt64](repeating: 0, count: 1000)
            let err = cm_bench_send(UInt32(size), UInt32(ticks.count), gap, &ticks)
            if err != 0 {
                lines.append("\(label): error \(err)")
                continue
            }
            lines.append("\(label) (\(size) B every \(gap) µs): \(fmt(ticks.map { Double($0) * k }))")
        }
        return lines.joined(separator: "\n")
    }
}
