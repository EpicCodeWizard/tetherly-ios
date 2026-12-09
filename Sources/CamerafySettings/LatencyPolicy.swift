import Foundation

/// Frames allowed inside the encoder at once. Each holds a camera buffer, so a stall that
/// queues many starves the capture pool and sends stale video.
public enum EncoderGate {
    /// 50 ms at 60 fps: covers the normal one or two in flight with RealTime on.
    public static let lowLatencyLimit = 3
    public static let maxLimit = 8

    /// enc.maxInFlight when set, else the profile's limit, else 0 (no limit: the default stream).
    public static func limit(setting: Int?, lowLatency: Bool) -> Int {
        if let n = setting { return min(max(n, 0), maxLimit) }
        return lowLatency ? lowLatencyLimit : 0
    }
}

public enum PreviewSizing {
    /// The preview is at most 1284 px wide on the largest iPhone, so 1280 looks the same.
    public static let fullWidth = 1280
    /// Width while the preview is parked in the portal's 2x2 pt slot (nobody sees it).
    public static let parkedWidth = 320

    /// Even dimensions, never larger than the source, same aspect ratio. nil for a bad source.
    public static func target(sourceWidth: Int, sourceHeight: Int, full: Bool) -> (width: Int, height: Int)? {
        guard sourceWidth > 0, sourceHeight > 0 else { return nil }
        let want = full ? fullWidth : parkedWidth
        if sourceWidth <= want { return (sourceWidth & ~1, sourceHeight & ~1) }
        let h = Int((Double(sourceHeight) * Double(want) / Double(sourceWidth)).rounded())
        return (want & ~1, max(2, h & ~1))
    }
}

/// The delivered-rate check behind the STATS10 fields and the RATE warning.
public enum RateCheck {
    public struct Window: Equatable, Sendable {
        public var frames: UInt64 = 0
        public var dropLate: UInt64 = 0
        public var dropOutOfBuffers: UInt64 = 0
        public var dropDiscontinuity: UInt64 = 0
        public var dropOther: UInt64 = 0
        public var inflightSkips: UInt64 = 0
        public var relocks: UInt64 = 0
        public init() {}
        public init(frames: UInt64, dropLate: UInt64 = 0, dropOutOfBuffers: UInt64 = 0, dropDiscontinuity: UInt64 = 0,
                    dropOther: UInt64 = 0, inflightSkips: UInt64 = 0, relocks: UInt64 = 0) {
            self.frames = frames
            self.dropLate = dropLate
            self.dropOutOfBuffers = dropOutOfBuffers
            self.dropDiscontinuity = dropDiscontinuity
            self.dropOther = dropOther
            self.inflightSkips = inflightSkips
            self.relocks = relocks
        }
    }

    public static func fps(_ w: Window, seconds: Double) -> Double { seconds > 0 ? Double(w.frames) / seconds : 0 }

    /// nil at 90 % of `expected` or better, else the likeliest reason from the window's drop counters.
    public static func shortfall(_ w: Window, seconds: Double, expected: Double) -> String? {
        guard expected > 0, seconds > 0 else { return nil }
        let got = fps(w, seconds: seconds)
        guard got < expected * 0.9 else { return nil }
        let head = String(format: "delivered %.1f of %.0f fps", got, expected)
        let drops = w.dropLate + w.dropOutOfBuffers + w.dropDiscontinuity + w.dropOther
        if w.dropOutOfBuffers > 0 && w.dropOutOfBuffers * 2 >= drops {
            return head + ": capture pool ran out of buffers (something holds camera buffers: encoder backlog or a display layer)"
        }
        if w.dropLate > 0 && w.dropLate * 2 >= drops {
            return head + ": frames arrived while the delegate was still busy (late drops)"
        }
        if w.relocks > 0 {
            return head + ": frame durations were moved and had to be locked again"
        }
        if drops > 0 {
            return head + ": frames dropped by the capture output (discontinuity or other)"
        }
        return head + ": no drops reported, so the camera itself is running slower (exposure, low light, system pressure)"
    }
}
