import Foundation

/// The multiplexed carrier's send side and the credit bookkeeping of both directions.
///
/// Sending: control frames first, then data by priority (realtime, interactive, bulk), round robin
/// among channels of the same priority, each frame capped at `maxFrame` and at the channel's
/// credit. Receiving: bytes the feature has consumed are given back to the peer as `credit`.
public struct Mux {
    public let maxFrame: Int
    public let initialWindow: Int
    /// credit goes back once this many bytes reached the feature (1: every delivery, as the
    /// contract pins; raise it to batch)
    public var grantThreshold = 1

    struct Lane {
        var priority: Priority
        var chunks: [[UInt8]] = []
        var head = 0
        var queued = 0
        var credit: Int
        var closing = false
        var unacked = 0

        mutating func take(_ n: Int) -> [UInt8] {
            var out: [UInt8] = []
            out.reserveCapacity(n)
            while out.count < n, !chunks.isEmpty {
                let c = chunks[0]
                let k = min(n - out.count, c.count - head)
                out.append(contentsOf: c[head..<head + k])
                head += k
                if head == c.count { chunks.removeFirst(); head = 0 }
            }
            queued -= out.count
            return out
        }
    }

    private var control: [Frame] = []
    private var lanes: [UInt32: Lane] = [:]
    private var rings: [[UInt32]] = [[], [], []]

    public init(maxFrame: Int, initialWindow: Int = DataLinkWire.initialWindow) {
        self.maxFrame = maxFrame
        self.initialWindow = initialWindow
    }

    public func has(_ ch: UInt32) -> Bool { lanes[ch] != nil }
    public func queued(_ ch: UInt32) -> Int { lanes[ch]?.queued ?? 0 }
    public func credit(_ ch: UInt32) -> Int { lanes[ch]?.credit ?? 0 }
    public var hasControl: Bool { !control.isEmpty }

    public mutating func open(_ ch: UInt32, priority: Priority) {
        guard lanes[ch] == nil else { return }
        lanes[ch] = Lane(priority: priority, credit: initialWindow)
        rings[priority.index].append(ch)
    }

    public mutating func pushControl(_ f: Frame) { control.append(f) }

    /// Queues bytes for a channel; ignored once the channel is closing or gone.
    public mutating func enqueue(_ ch: UInt32, _ bytes: [UInt8]) {
        guard !bytes.isEmpty, var l = lanes[ch], !l.closing else { return }
        l.chunks.append(bytes)
        l.queued += bytes.count
        lanes[ch] = l
    }

    /// The peer allows `n` more bytes.
    public mutating func grant(_ ch: UInt32, _ n: Int) {
        guard var l = lanes[ch] else { return }
        l.credit = min(l.credit + n, Int(Int32.max))
        lanes[ch] = l
    }

    /// The local feature took `n` bytes off this channel: credit them back once enough piled up.
    public mutating func consumed(_ ch: UInt32, _ n: Int) {
        guard var l = lanes[ch] else { return }
        l.unacked += n
        if l.unacked >= grantThreshold {
            control.append(.credit(ch, UInt32(l.unacked)))
            l.unacked = 0
        }
        lanes[ch] = l
    }

    /// Graceful close: `close` goes out after the bytes already queued.
    public mutating func finish(_ ch: UInt32) {
        guard var l = lanes[ch] else { return }
        l.closing = true
        lanes[ch] = l
    }

    /// The channel is gone (the peer closed it): queued bytes are dropped, nothing more is sent.
    public mutating func drop(_ ch: UInt32) {
        guard let l = lanes.removeValue(forKey: ch) else { return }
        rings[l.priority.index].removeAll { $0 == ch }
    }

    public mutating func next() -> Frame? {
        if !control.isEmpty { return control.removeFirst() }
        for p in 0..<rings.count {
            let ring = rings[p]
            for (i, ch) in ring.enumerated() {
                guard var l = lanes[ch] else { continue }
                if l.queued > 0 && l.credit > 0 {
                    let payload = l.take(min(maxFrame, l.credit, l.queued))
                    l.credit -= payload.count
                    lanes[ch] = l
                    rings[p] = Array(ring[(i + 1)...] + ring[...i])
                    return Frame(.data, channel: ch, payload: payload)
                }
                if l.queued == 0 && l.closing {
                    lanes[ch] = nil
                    rings[p].remove(at: i)
                    return Frame(.close, channel: ch)
                }
            }
        }
        return nil
    }
}
