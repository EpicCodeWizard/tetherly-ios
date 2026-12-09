import Foundation

/// Nearest-rank percentile of `values` (0...100). nil when empty.
public func percentile(_ values: [Double], _ p: Double) -> Double? {
    guard !values.isEmpty else { return nil }
    let s = values.sorted()
    let rank = Int((p / 100 * Double(s.count)).rounded(.up))
    return s[min(max(rank, 1), s.count) - 1]
}

/// Mean absolute difference between consecutive samples (RFC 3550 style, without smoothing).
public func jitter(_ values: [Double]) -> Double? {
    guard values.count > 1 else { return nil }
    var sum = 0.0
    for i in 1..<values.count { sum += abs(values[i] - values[i - 1]) }
    return sum / Double(values.count - 1)
}

/// Receiver-side bookkeeping for numbered load frames: received, reordered (arrived after a
/// higher number), duplicated, bytes, and the longest gap between arrivals (stall).
public struct SeqTracker: Equatable {
    public private(set) var received = 0
    public private(set) var reordered = 0
    public private(set) var duplicated = 0
    public private(set) var bytes = 0
    public private(set) var maxGapMs = 0.0
    private var seen = Set<Int>()
    private var highest = -1
    private var lastAt: Double?

    public init() {}

    public mutating func add(seq: Int, bytes n: Int, atMs: Double) {
        if let l = lastAt { maxGapMs = max(maxGapMs, atMs - l) }
        lastAt = atMs
        if seen.contains(seq) { duplicated += 1; return }
        seen.insert(seq)
        received += 1; bytes += n
        if seq < highest { reordered += 1 } else { highest = seq }
    }

    public func report(method: String) -> MeasureFrame {
        .report(method: method, received: received, reordered: reordered, duplicated: duplicated, bytes: bytes, stallMaxMs: maxGapMs)
    }
}

/// Folds the sender's own numbers and the receiver's report into LinkMetrics.
public func finishMetrics(_ m: inout LinkMetrics, rtts: [Double], loadMs: Double, report: MeasureFrame?) {
    m.rttSamples = rtts.count
    m.rttP50Ms = percentile(rtts, 50)
    m.rttP99Ms = percentile(rtts, 99)
    m.jitterMs = jitter(rtts)
    if case .report(_, let r, let o, let d, let b, let st)? = report {
        m.received = r; m.reordered = o; m.duplicated = d
        m.lossPct = m.sent > 0 ? max(0, Double(m.sent - r)) / Double(m.sent) * 100 : nil
        m.peerStallMaxMs = m.reliable ? st : nil
        if loadMs > 0 { m.throughputMbps = Double(b) * 8 / (loadMs / 1000) / 1e6 }
    } else if m.reliable, loadMs > 0, m.sentBytes > 0 {
        // a reliable method delivered everything it accepted; without a report this is the send rate
        m.throughputMbps = Double(m.sentBytes) * 8 / (loadMs / 1000) / 1e6
    }
}
