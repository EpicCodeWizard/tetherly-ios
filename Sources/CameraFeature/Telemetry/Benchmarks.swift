import AVFoundation
import CameraRuntime
import CameraSettings
import Foundation
import Network

enum Benchmarks {
    static let encoderSamples = 1000

    static let encoderConfigs: [EncoderConfig] = {
        let d = SettingsEngine.shared.encoderConfig()
        func c(_ p: H264Profile = d.profile, realTime: Bool, efrFromCapture: Bool) -> EncoderConfig {
            var x = d
            x.profile = p
            x.realTime = realTime
            x.expectedFPSFromCapture = efrFromCapture
            x.expectedFPS = nil
            return x
        }
        // no low-latency rate control configs: it hung the encoder and rebooted the phone
        // no slice, bitrate or speed sweeps (no effect on encode time); RealTime=true cost ~5 ms a frame
        return [
            c(realTime: true, efrFromCapture: true),  // the original configuration
            c(realTime: false, efrFromCapture: true),
            c(realTime: false, efrFromCapture: false),
            c(.constrainedHigh, realTime: false, efrFromCapture: false),
            d,
        ]
    }()

    // MARK: Latency bench (one change at a time)

    struct LatencyExperiment {
        let name: String
        let changes: [(String, SettingState)]
        var binnedFormat = false
    }

    static let latencyExperiments: [LatencyExperiment] = [
        .init(name: "baseline", changes: []),
        .init(name: "B2 video HDR off", changes: [("dev.videoHDR", .set(.bool(false)))]),
        .init(name: "B2 GDC off", changes: [("dev.gdc", .set(.bool(false)))]),
        .init(name: "B2 low-light boost off", changes: [("dev.lowLightBoostAuto", .set(.bool(false)))]),
        .init(name: "B3 max exposure 1/60", changes: [("dev.maxExposureDuration", .set(.double(1.0 / 60)))]),
        .init(name: "B3 max exposure 1/120", changes: [("dev.maxExposureDuration", .set(.double(1.0 / 120)))]),
        .init(name: "B3 max exposure 1/240", changes: [("dev.maxExposureDuration", .set(.double(1.0 / 240)))]),
        .init(name: "B4 binned 1080p60 format", changes: [], binnedFormat: true),
        .init(name: "A4 ExpectedFrameRate=capture", changes: [("enc.expectedFrameRate", .set(.double(0)))]),
        .init(name: "A7 bitrate 30M", changes: [("enc.bitrate1080p60", .set(.int(30_000_000)))]),
        .init(name: "A7 bitrate 40M", changes: [("enc.bitrate1080p60", .set(.int(40_000_000)))]),
        .init(name: "A7 DataRateLimits 1.5x", changes: [("enc.dataRateFactor", .set(.double(1.5)))]),
        .init(name: "B7 preview every 2nd frame", changes: [("app.previewDivisor", .set(.int(2)))]),
        .init(name: "baseline (repeat)", changes: []),
    ]

    static func runLatency(engine: CaptureEngine, aggregator: TelemetryAggregator, base: CaptureSelection,
                           preview: PreviewRenderer, progress: @escaping @Sendable (String) -> Void) -> String {
        let settings = SettingsEngine.shared
        let device = engine.currentDevice
        var out = ["LATENCY BENCH: 600 frames per item after \(TelemetryAggregator.warmupFrames) warm-up, µs p50/p95/p99/max; thermal \(ProcessInfo.processInfo.thermalState.name), lowPower \(ProcessInfo.processInfo.isLowPowerModeEnabled), client \(cf_video_connected(engine.video))",
                   "item                         isp (PTS->delegate)      encode                   out->sent          sensor->sent            notes"]
        for (i, exp) in latencyExperiments.enumerated() {
            progress("latency bench \(i + 1)/\(latencyExperiments.count): \(exp.name)")
            var saved: [(SettingDescriptor, SettingState?)] = []
            var notes: [String] = []
            for (id, state) in exp.changes {
                guard let d = settings.descriptor(id) else { notes.append("unknown \(id)"); continue }
                let dev = d.perDevice ? device?.uniqueID : nil
                saved.append((d, settings.store.isExplicit(d, device: dev) ? settings.store.state(d, device: dev) : nil))
                settings.store.set(d, state, device: dev)
            }
            if exp.binnedFormat {
                guard let dev = device, let idx = dev.formats.firstIndex(where: { f in
                    let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                    return d.width == 1920 && d.height == 1080 && f.isVideoBinned
                        && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                        && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.99 }
                }) else {
                    out.append(exp.name.padding(toLength: 29, withPad: " ", startingAt: 0) + "skipped: no binned 1080p60 420v format")
                    continue
                }
                var sel = base
                sel.formatIndex = idx
                do { _ = try engine.apply(sel); engine.start() } catch { notes.append("apply failed: \(error.localizedDescription)") }
                notes.append("format #\(idx)")
            }
            reapply(engine, exp.changes.map(\.0), preview: preview)
            for (id, _) in exp.changes {
                if case .unsupported(let why) = settings.store.result(id) { notes.append("\(id) unsupported: \(why)") }
                if let rb = settings.readback(id) { notes.append("\(id)=\(rb)") }
            }
            if let dev = device {
                notes.append(String(format: "exp %.2f ms ISO %.0f HDR %@", dev.exposureDuration.seconds * 1000, dev.iso,
                                    dev.activeFormat.isVideoHDRSupported ? (dev.isVideoHDREnabled ? "on" : "off") : "n/a"))
            }
            cf_counter_add(engine.counters, CF_C_GENERATION, 1)
            let gen = cf_counter_load(engine.counters, CF_C_GENERATION)
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var samples: [cf_frame_times] = []
            aggregator.collect(generation: gen, count: 600) { s in
                samples = s
                sem.signal()
            }
            let timedOut = sem.wait(timeout: .now() + 30) == .timedOut
            out.append(latencyLine(exp.name, samples, notes: notes + (timedOut ? ["timed out"] : [])))
            for (d, prev) in saved {
                let dev = d.perDevice ? device?.uniqueID : nil
                if let prev { settings.store.set(d, prev, device: dev) } else { settings.store.clear(d, device: dev) }
            }
            if exp.binnedFormat { _ = try? engine.apply(base); engine.start() }
            reapply(engine, exp.changes.map(\.0), preview: preview)
        }
        return out.joined(separator: "\n")
    }

    private static func reapply(_ engine: CaptureEngine, _ ids: [String], preview: PreviewRenderer) {
        if ids.contains(where: { $0.hasPrefix("dev.") }) { engine.reapplyDeviceSettings() }
        if ids.contains(where: { $0.hasPrefix("enc.") }) { try? engine.reapplyEncoderSettings() }
        if ids.contains("app.previewDivisor") { preview.divisor = max(1, SettingsEngine.shared.int("app.previewDivisor") ?? 1) }
    }

    private static func latencyLine(_ name: String, _ samples: [cf_frame_times], notes: [String]) -> String {
        let us = usPerTick
        let offset = Int64(bitPattern: mach_continuous_time() &- mach_absolute_time())
        func pts(_ t: cf_frame_times) -> UInt64 {
            let abs = CMClockConvertHostTimeToSystemUnits(CMTime(value: t.pts_value, timescale: t.pts_timescale))
            return UInt64(bitPattern: Int64(bitPattern: abs) &+ offset)
        }
        func d(_ a: UInt64, _ b: UInt64) -> Double { b >= a ? Double(b - a) * us : -Double(a - b) * us }
        let ok = samples.filter { $0.flags & UInt8(CF_F_ENC_ERROR | CF_F_ENC_DROPPED) == 0 }
        let sent = ok.filter { $0.flags & UInt8(CF_F_SENT) != 0 }
        func f(_ v: [Double]) -> String {
            guard let s = RollingWindow.stats(v) else { return "-".padding(toLength: 24, withPad: " ", startingAt: 0) }
            return String(format: "%5.0f/%5.0f/%5.0f/%6.0f", s.p50, s.p95, s.p99, s.max).padding(toLength: 24, withPad: " ", startingAt: 0)
        }
        return name.padding(toLength: 29, withPad: " ", startingAt: 0)
            + f(ok.map { d(pts($0), $0.delegate_entry) }) + " " + f(ok.map { d($0.encode_submit, $0.encode_first_callback) }) + " "
            + f(sent.map { d($0.encode_first_callback, $0.last_byte) }) + " " + f(sent.map { d(pts($0), $0.last_byte) }) + " "
            + notes.joined(separator: "; ")
    }

    // MARK: FPS ladder

    static func runLadder(engine: CaptureEngine, aggregator: TelemetryAggregator, progress: @escaping @Sendable (String) -> Void) -> String {
        guard let device = engine.currentDevice else { return "FPS LADDER: no camera" }
        struct Step { let w: Int32, h: Int32, rate: FrameRate, index: Int, mbps: Int }
        var steps: [String: Step] = [:]
        for (i, f) in device.formats.enumerated() where CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            for rate in FrameRate.standard where rate.fps > 60.01 {
                guard f.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate - 0.001 <= rate.fps && rate.fps <= $0.maxFrameRate + 0.001 }) else { continue }
                let key = FormatHealth.key(d.width, d.height, rate.fps)
                if steps[key] != nil && f.isVideoBinned { continue }  // prefer unbinned
                steps[key] = Step(w: d.width, h: d.height, rate: rate, index: i,
                                  mbps: VideoEncoder.h264Level(width: d.width, height: d.height, fps: rate.fps).mbps)
            }
        }
        var out = ["FPS LADDER: every 420v rate above 60 fps, lightest first; client connected: \(cf_video_connected(engine.video))"]
        let ordered = steps.sorted { $0.value.mbps < $1.value.mbps }
        for (key, _) in ordered where FormatHealth.isTimingFailure(key) {
            // Only a timing verdict under an older pass rule; nothing hung, so test it again.
            FormatHealth.clear(key)
            out.append("\(key): re-testing (earlier failure was a timing verdict only)")
        }
        for (key, s) in ordered {
            if let reason = StreamLimits.refusal(width: s.w, height: s.h, fps: s.rate.fps) {
                out.append("\(key): skipped, \(reason)")
                continue
            }
            if case .ok(let note)? = FormatHealth.status(key) {
                out.append("\(key): already ok (\(note))")
                continue
            }
        }
        out.append("format          MB/s       result   enc p50/p95/p99/max µs     fps achieved  drops  capture->last byte p50/p99 µs")
        let us = usPerTick
        var stopped = false
        for (key, s) in ordered where !stopped {
            if StreamLimits.refusal(width: s.w, height: s.h, fps: s.rate.fps) != nil { continue }
            if case .ok? = FormatHealth.status(key) { continue }
            progress("FPS ladder: \(key)")
            bootCheckpoint("LADDER attempt \(key) (format #\(s.index), \(s.mbps) MB/s)")
            let sel = CaptureSelection(deviceID: device.uniqueID, formatIndex: s.index, frameRate: s.rate,
                                       pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            do { _ = try engine.apply(sel) } catch {
                FormatHealth.finishAttempt()
                FormatHealth.record(key, .failed("apply failed: \(error.localizedDescription)"))
                out.append("\(key): FAILED, \(error.localizedDescription)")
                stopped = true
                break
            }
            engine.start()
            guard engine.hasEncoder else {
                out.append("\(key): FAILED, no encoder after apply; stopping (a hung setup needs a phone restart)")
                stopped = true
                break
            }
            let gen = cf_counter_load(engine.counters, CF_C_GENERATION)
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var samples: [cf_frame_times] = []
            aggregator.collect(generation: gen, count: Int(s.rate.fps * 3)) { got in
                samples = got
                sem.signal()
            }
            let timedOut = sem.wait(timeout: .now() + 20) == .timedOut
            FormatHealth.finishAttempt()
            let ok = samples.filter { $0.flags & UInt8(CF_F_ENC_ERROR | CF_F_ENC_DROPPED) == 0 }
            let drops = samples.count - ok.count
            let enc = RollingWindow.stats(ok.map { Double($0.encode_first_callback &- $0.encode_submit) * us }) ?? StageStats()
            let e2e = RollingWindow.stats(ok.filter { $0.flags & UInt8(CF_F_SENT) != 0 }.map { Double($0.last_byte &- $0.delegate_entry) * us })
            let span = ok.count > 1 ? Double(ok.last!.pts_value) / Double(ok.last!.pts_timescale) - Double(ok.first!.pts_value) / Double(ok.first!.pts_timescale) : 0
            let fps = span > 0 ? Double(ok.count - 1) / span : 0
            // pass: full rate, no drops, p95 encode within one frame interval; p99 is reported only
            let interval = 1e6 / s.rate.fps
            let keepsUp = !timedOut && drops == 0 && fps >= s.rate.fps * 0.9 && enc.p95 < interval
            let verdict = keepsUp ? (enc.p99 < interval ? "ok" : "ok*") : "FAILED"
            out.append(key.padding(toLength: 16, withPad: " ", startingAt: 0)
                       + "\(s.mbps)".padding(toLength: 11, withPad: " ", startingAt: 0)
                       + verdict.padding(toLength: 9, withPad: " ", startingAt: 0)
                       + String(format: "%5.0f/%5.0f/%5.0f/%-6.0f %8.1f  %5d  %@", enc.p50, enc.p95, enc.p99, enc.max, fps, drops,
                                e2e.map { String(format: "%.0f/%.0f", $0.p50, $0.p99) } ?? "-")
                       + (timedOut ? "  (timed out collecting frames)" : ""))
            let detail = String(format: "%.1f of %.0f fps, %d drops, encode p50 %.0f p95 %.0f p99 %.0f µs vs %.0f µs per frame",
                                fps, s.rate.fps, drops, enc.p50, enc.p95, enc.p99, interval)
            if keepsUp {
                FormatHealth.record(key, .ok("FPS ladder: " + detail + (enc.p99 < interval ? "" : " (rare slow frames)")))
            } else {
                FormatHealth.record(key, .failed(FormatHealth.timingFailurePrefix + " (" + detail + ")"))
                stopped = true
            }
        }
        if stopped { out.append("stopped at the first failure") }
        out.append("ok* = keeps up, but p99 encode exceeds one frame interval (rare slow frames)")
        if let base = device.formats.enumerated().first(where: { _, f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return d.width == 1920 && d.height == 1080 && !f.isVideoBinned
                && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= 59.99 && $0.minFrameRate <= 60.01 }
        }) {
            _ = try? engine.apply(CaptureSelection(deviceID: device.uniqueID, formatIndex: base.offset, frameRate: FrameRate(value: 1, timescale: 60),
                                                   pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
            engine.start()
        }
        return out.joined(separator: "\n")
    }

    // MARK: format switches

    static let switchRepeats = 10

    static func runSwitches(engine: CaptureEngine, progress: @escaping @Sendable (String) -> Void) -> String {
        guard let device = engine.currentDevice else { return "SWITCH BENCH: no camera" }
        func sel(_ w: Int32, _ h: Int32, _ fps: Int32) -> CaptureSelection? {
            let rate = FrameRate(value: 1, timescale: fps)
            let candidates = device.formats.enumerated().filter { _, f in
                let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
                return d.width == w && d.height == h
                    && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    && f.videoSupportedFrameRateRanges.contains { $0.minFrameRate - 0.001 <= rate.fps && rate.fps <= $0.maxFrameRate + 0.001 }
            }
            guard let (i, _) = candidates.sorted(by: { !$0.1.isVideoBinned && $1.1.isVideoBinned }).first else { return nil }
            return CaptureSelection(deviceID: device.uniqueID, formatIndex: i, frameRate: rate,
                                    pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        }
        guard let base = sel(1920, 1080, 60) else { return "SWITCH BENCH: no 1920x1080 420v 60 fps format" }
        let targets: [(String, CaptureSelection?)] = [
            ("a 1080p60->1080p30", sel(1920, 1080, 30)), ("b 1080p60->720p60", sel(1280, 720, 60)),
            ("c 1080p60->2160p30", sel(3840, 2160, 30)),
        ]
        var out = ["SWITCH BENCH: \(switchRepeats) round trips per target, client connected: \(cf_video_connected(engine.video))"]

        // formats beyond StreamLimits must be refused by apply itself, with the stream still running
        let refusalTargets: [(String, CaptureSelection?)] = [("1920x1080@240", sel(1920, 1080, 240)), ("4032x3024@30", sel(4032, 3024, 30))]
        for (name, s) in refusalTargets {
            guard let s else { out.append("refusal \(name): no such 420v format on this camera"); continue }
            let sentBefore = cf_counter_load(engine.counters, CF_C_VIDEO_FRAMES_SENT)
            let encodedBefore = cf_counter_load(engine.counters, CF_C_ENC_FRAMES)
            do {
                _ = try engine.apply(s)
                out.append("refusal \(name): FAILED, the switch was attempted")
                return out.joined(separator: "\n")
            } catch CaptureError.unstreamable(let reason) {
                usleep(500_000)
                let encoded = cf_counter_load(engine.counters, CF_C_ENC_FRAMES) - encodedBefore
                let sent = cf_counter_load(engine.counters, CF_C_VIDEO_FRAMES_SENT) - sentBefore
                out.append("refusal \(name): refused up front, encoder kept running (\(encoded) frames encoded, \(sent) sent in the next 0.5 s): \(reason)")
            } catch {
                out.append("refusal \(name): unexpected error \(error.localizedDescription)")
            }
        }
        out.append("switch                     n  apply ms p50/max   rebuild gap ms p50/max (gaps measured)")

        /// Applies and waits until the new session has sent its first IDR (or 3 s without a client).
        func step(_ s: CaptureSelection) -> (apply: Double, gap: Double?)? {
            engine.collectRebuild()  // drop anything stale
            let t0 = Date()
            do { _ = try engine.apply(s) } catch {
                out.append("apply failed: \(error.localizedDescription)")
                return nil
            }
            engine.start()
            let apply = Date().timeIntervalSince(t0) * 1000
            guard engine.hasEncoder else {
                out.append("no encoder after apply (setup failed); stopping")
                return nil
            }
            let deadline = Date().addingTimeInterval(3)
            while Date() < deadline {
                if let g = engine.collectRebuild() { return (apply, g) }
                usleep(10_000)
            }
            return (apply, nil)
        }

        for (name, target) in targets {
            guard let target else { out.append("\(name): no matching format"); continue }
            var applies: [Double] = [], gaps: [Double] = []
            for i in 0..<switchRepeats {
                progress("switch bench \(name) \(i + 1)/\(switchRepeats)")
                guard let there = step(target), let back = step(base) else {
                    out.append("\(name): stopped at round trip \(i + 1)")
                    return out.joined(separator: "\n")
                }
                applies += [there.apply, back.apply]
                gaps += [there.gap, back.gap].compactMap { $0 }.filter { $0 >= 0 }
            }
            func pm(_ v: [Double]) -> String {
                guard !v.isEmpty else { return "-" }
                let s = v.sorted()
                return String(format: "%.0f/%.0f", s[s.count / 2], s[s.count - 1])
            }
            out.append(name.padding(toLength: 26, withPad: " ", startingAt: 0)
                       + "\(applies.count)".padding(toLength: 4, withPad: " ", startingAt: 0)
                       + pm(applies).padding(toLength: 19, withPad: " ", startingAt: 0)
                       + "\(pm(gaps)) (\(gaps.count))")
        }
        return out.joined(separator: "\n")
    }

    static func runEncoder(engine: CaptureEngine, aggregator: TelemetryAggregator, progress: @escaping @Sendable (String) -> Void) -> String {
        var out = ["ENCODER BENCH: \(encoderSamples) frames per config after \(TelemetryAggregator.warmupFrames) warm-up, µs"]
        out.append("config                 enc p50   p95   p99   max | cb/frame spread µs | slices  Mbps  drops | warm-up frames, last µs")
        for (i, config) in encoderConfigs.enumerated() {
            progress("encoder bench \(i + 1)/\(encoderConfigs.count): \(config.label)")
            let setup: EncoderSetup?
            do { setup = try engine.reconfigureEncoder(config) } catch {
                out.append("\(config.label): \(error.localizedDescription)")
                if case EncoderError.setupHung = error {
                    out.append("bench aborted: a hung encoder setup may have wedged the encoder service")
                    return out.joined(separator: "\n")
                }
                continue
            }
            guard let setup else { return "ENCODER BENCH: no active camera format" }
            let gen = cf_counter_load(engine.counters, CF_C_GENERATION)
            let extraBefore = cf_counter_load(engine.counters, CF_C_EXTRA_CALLBACKS)
            let sem = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var samples: [cf_frame_times] = []
            aggregator.collect(generation: gen, count: encoderSamples) { s in
                samples = s
                sem.signal()
            }
            if sem.wait(timeout: .now() + 60) == .timedOut {
                out.append("\(config.label): timed out waiting for frames")
                continue
            }
            out.append(line(config, setup, samples, extra: cf_counter_load(engine.counters, CF_C_EXTRA_CALLBACKS) - extraBefore,
                            spreadTicks: cf_counter_load(engine.counters, CF_C_MAX_CB_SPREAD)))
            if !setup.failedProperties.isEmpty { out.append("   rejected: " + setup.failedProperties.joined(separator: "; ")) }
        }
        if let s = engine.encoderSetup { out.append("properties (\(s.config.label)): " + s.properties.joined(separator: "; ")) }
        return out.joined(separator: "\n")
    }

    private static func line(_ c: EncoderConfig, _ s: EncoderSetup, _ samples: [cf_frame_times], extra: UInt64, spreadTicks: UInt64) -> String {
        let us = usPerTick
        let ok = samples.filter { $0.flags & UInt8(CF_F_ENC_ERROR | CF_F_ENC_DROPPED) == 0 }
        let enc = RollingWindow.stats(ok.map { Double($0.encode_first_callback &- $0.encode_submit) * us }) ?? StageStats()
        let drops = samples.count - ok.count
        let slices = ok.isEmpty ? 0 : Double(ok.reduce(0) { $0 + Int($1.slice_count) }) / Double(ok.count)
        let seconds = ok.count > 1 ? (Double(ok.last!.pts_value) / Double(ok.last!.pts_timescale) - Double(ok.first!.pts_value) / Double(ok.first!.pts_timescale)) : 0
        let mbps = seconds > 0 ? Double(ok.dropFirst().reduce(0) { $0 + Int($1.encoded_bytes) }) * 8 / seconds / 1e6 : 0
        let cbPerFrame = ok.isEmpty ? 0 : 1 + Double(extra) / Double(ok.count)
        return c.label.padding(toLength: 21, withPad: " ", startingAt: 0)
            + String(format: "%6.0f %5.0f %5.0f %5.0f | %8.3f %9.0f | %6.2f %5.1f %6d | %d, %.0f",
                     enc.p50, enc.p95, enc.p99, enc.max, cbPerFrame, Double(spreadTicks) * us,
                     slices, mbps, drops, s.warmupMicros.count, s.warmupMicros.last ?? 0)
    }

    // MARK: transport

    static let transportSizes: [UInt32] = [1_024, 16_384, 65_536, 204_800]
    static let transportCount: UInt32 = 1000
    static let gapMicros: UInt32 = 2000

    static func runTransport(progress: @escaping @Sendable (String) -> Void) -> String {
        var out = ["TRANSPORT BENCH: \(transportCount) sends per size, \(gapMicros) µs apart, loopback, µs per send"]
        out.append("path                      size    p50    p95    p99  p99.9    max")
        for size in transportSizes {
            for nonblocking in [true, false] {
                progress("transport bench: BSD \(nonblocking ? "non-blocking" : "blocking") \(size) B")
                var ticks = [UInt64](repeating: 0, count: Int(transportCount))
                let err = cf_bench_bsd_send(size, transportCount, gapMicros, nonblocking, &ticks)
                let label = "BSD writev \(nonblocking ? "nonblock" : "blocking")"
                out.append(err == 0 ? row(label, size, ticks.map { Double($0) * usPerTick }) : "\(label) \(size): errno \(err)")
            }
            progress("transport bench: NWConnection \(size) B")
            switch nwSend(size: Int(size)) {
            case .success(let (call, processed)):
                out.append(row("NW send() call", size, call))
                out.append(row("NW send -> processed", size, processed))
            case .failure(let e):
                out.append("NWConnection \(size): \(e)")
            }
        }
        out.append("BSD writev returns once bytes are in the socket buffer; the comparable NW figure is send -> processed.")
        return out.joined(separator: "\n")
    }

    private static func row(_ label: String, _ size: UInt32, _ values: [Double]) -> String {
        let s = RollingWindow.stats(values) ?? StageStats()
        return label.padding(toLength: 22, withPad: " ", startingAt: 0)
            + String(format: "%8d %6.1f %6.1f %6.1f %6.1f %6.1f", size, s.p50, s.p95, s.p99, s.p999, s.max)
    }

    private struct BenchError: Error, CustomStringConvertible {
        let description: String
    }

    private static func nwSend(size: Int) -> Result<([Double], [Double]), BenchError> {
        let params = NWParameters.tcp
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options { tcp.noDelay = true }
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let queue = DispatchQueue(label: "com.tetherly.dev.camera.bench.nw", qos: .userInteractive)
        guard let listener = try? NWListener(using: params) else { return .failure(BenchError(description: "listener failed")) }
        defer { listener.cancel() }
        let ready = DispatchSemaphore(value: 0)
        let accepted = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var server: NWConnection?
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { conn in
            server = conn
            conn.stateUpdateHandler = { if case .ready = $0 { accepted.signal() } }
            conn.start(queue: queue)
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let port = listener.port else {
            return .failure(BenchError(description: "listener never became ready"))
        }
        let err = cf_bench_connect_drain(port.rawValue)
        guard err == 0 else { return .failure(BenchError(description: "connect errno \(err)")) }
        guard accepted.wait(timeout: .now() + 5) == .success, let conn = server else {
            return .failure(BenchError(description: "no connection"))
        }
        defer { conn.cancel() }
        var payload = Data(count: size + 4)
        payload[3] = 1
        var call: [Double] = []
        var processed: [Double] = []
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var t2: UInt64 = 0
        for _ in 0..<Int(transportCount) {
            let t0 = mach_continuous_time()
            conn.send(content: payload, completion: .contentProcessed { _ in
                t2 = mach_continuous_time()
                done.signal()
            })
            let t1 = mach_continuous_time()
            guard done.wait(timeout: .now() + 2) == .success else { return .failure(BenchError(description: "send stalled")) }
            call.append(Double(t1 - t0) * usPerTick)
            processed.append(Double(t2 - t0) * usPerTick)
            usleep(gapMicros)
            payload[4] &+= 1  // keep it a distinct buffer each time, as a real frame would be
        }
        return .success((call, processed))
    }

    static let usPerTick: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1000
    }()
}
