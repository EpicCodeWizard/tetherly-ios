import Foundation

/// In-memory `ByteStream`; `pair()` returns two connected ends. For tests and in-process bridges.
public final class MemoryByteStream: ByteStream, @unchecked Sendable {
    private let incoming: Pipe
    private let outgoing: Pipe

    private init(incoming: Pipe, outgoing: Pipe) { self.incoming = incoming; self.outgoing = outgoing }

    public static func pair() -> (MemoryByteStream, MemoryByteStream) {
        let a = Pipe(), b = Pipe()
        return (MemoryByteStream(incoming: a, outgoing: b), MemoryByteStream(incoming: b, outgoing: a))
    }

    public func read(max: Int) async throws -> Data { try await incoming.read(max: max) }
    public func write(_ d: Data) async throws { try Task.checkCancellation(); try outgoing.write(d) }
    public func close() async { outgoing.close(); incoming.close() }

    public struct ClosedError: Error, Sendable {}

    /// Hands written chunks out as they are (large ones uncopied) and joins small ones.
    final class Pipe: @unchecked Sendable {
        private let lock = NSLock()
        private var chunks: [Data] = []
        private var head = 0
        private var closed = false
        private var waiter: (id: UInt64, cont: CheckedContinuation<Void, Never>)?
        private var nextID: UInt64 = 0
        static let passThrough = 16 * 1024

        func write(_ d: Data) throws {
            lock.lock()
            if closed { lock.unlock(); throw ClosedError() }
            if !d.isEmpty { chunks.append(d) }
            let w = waiter
            waiter = nil
            lock.unlock()
            w?.cont.resume()
        }

        func close() {
            lock.lock()
            closed = true
            let w = waiter
            waiter = nil
            lock.unlock()
            w?.cont.resume()
        }

        private enum Step { case data(Data), eof, wait(UInt64) }

        /// Caller holds the lock. Nil when nothing is buffered.
        private func take(max: Int) -> Data? {
            guard head < chunks.count else { return nil }
            let first = chunks[head]
            var out: Data
            if first.count > max {
                out = first.prefix(max)
                chunks[head] = first.dropFirst(max)
                return out
            }
            head += 1
            out = first
            if first.count < Pipe.passThrough {
                // join the small chunks behind it (one read for a burst of small frames)
                while head < chunks.count, out.count + chunks[head].count <= max, chunks[head].count < Pipe.passThrough {
                    out.append(chunks[head])
                    head += 1
                }
            }
            if head == chunks.count {
                chunks.removeAll(keepingCapacity: true)
                head = 0
            } else if head >= 64 {
                chunks.removeFirst(head)
                head = 0
            }
            return out
        }

        func readAvailable(max: Int) -> Data? {
            lock.withLock { take(max: Swift.max(1, max)) }
        }

        func read(max: Int) async throws -> Data {
            let max = Swift.max(1, max)
            while true {
                try Task.checkCancellation()
                let step: Step = lock.withLock {
                    if let d = take(max: max) { return .data(d) }
                    if closed { return .eof }
                    nextID += 1
                    return .wait(nextID)
                }
                let id: UInt64
                switch step {
                case .data(let d): return d
                case .eof: return Data()
                case .wait(let i): id = i
                }
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        lock.lock()
                        if head < chunks.count || closed || Task.isCancelled {
                            lock.unlock()
                            c.resume()
                            return
                        }
                        waiter = (id, c)
                        lock.unlock()
                    }
                } onCancel: {
                    lock.lock()
                    var w: CheckedContinuation<Void, Never>?
                    if let cur = waiter, cur.id == id { w = cur.cont; waiter = nil }
                    lock.unlock()
                    w?.resume()
                }
            }
        }
    }
}

extension MemoryByteStream: BufferedByteStream {
    func readAvailable(max: Int) -> Data? { incoming.readAvailable(max: max) }
}
