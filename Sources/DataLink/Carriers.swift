import Foundation
import Network
import DataLinkCore
import LinkProbe

/// A TCP connection from a listener (usbmux on loopback, or Wi-Fi). Callbacks run on the hub queue.
final class NWCarrier: DataCarrier {
    let kind: TransportKind
    private let conn: NWConnection
    private var eof = false

    init(_ conn: NWConnection, kind: TransportKind) {
        self.conn = conn
        self.kind = kind
    }

    func start(queue: DispatchQueue) {
        conn.stateUpdateHandler = { [conn] st in
            // a failed connection still holds its pending receive: cancelling completes it with an error
            if case .failed = st { conn.cancel() }
        }
        conn.start(queue: queue)
    }

    func read(_ done: @escaping (Data?) -> Void) {
        if eof { done(nil); return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, complete, error in
            if complete || error != nil { self?.eof = true }
            if let d = data, !d.isEmpty { done(d) } else { done(nil) }
        }
    }

    func send(_ data: Data, done: @escaping (Bool) -> Void) {
        conn.send(content: data, completion: .contentProcessed { error in done(error == nil) })
    }

    func close() { conn.cancel() }
}

#if canImport(CoreBluetooth)
/// One PC subscription to the data notify characteristic. Bytes come from the BLE queue and are
/// moved to the hub queue; the hub only ever touches this on its queue.
final class BLECarrier: DataCarrier {
    let kind = TransportKind.bluetooth
    private let generation: Int
    private let q: DispatchQueue
    private var buf = Data()
    private var pending: ((Data?) -> Void)?
    private var closed = false

    init(generation: Int, queue: DispatchQueue) {
        self.generation = generation
        q = queue
    }

    func start(queue: DispatchQueue) {}

    func incoming(_ bytes: [UInt8]) {
        q.async {
            guard !self.closed else { return }
            if let p = self.pending { self.pending = nil; p(Data(bytes)) } else { self.buf.append(contentsOf: bytes) }
        }
    }

    func peerClosed() { q.async { self.finish() } }

    func read(_ done: @escaping (Data?) -> Void) {
        if !buf.isEmpty { let d = buf; buf = Data(); done(d) } else if closed { done(nil) } else { pending = done }
    }

    func send(_ data: Data, done: @escaping (Bool) -> Void) {
        let q = self.q
        BLEDataPipe.send([UInt8](data), generation: generation) { ok in q.async { done(ok) } }
    }

    /// The peripheral cannot drop the PC; the subscription stays and its later bytes are ignored.
    /// A new carrier starts with the PC's next subscription.
    func close() { finish() }

    private func finish() {
        guard !closed else { return }
        closed = true
        buf = Data()
        let p = pending
        pending = nil
        p?(nil)
    }
}

/// Turns BLE data subscriptions into carriers for the hub. Called on the BLE queue.
final class BLEBridge: BLEDataSink {
    private let hub: LinkHub
    private var current: BLECarrier?

    init(hub: LinkHub) { self.hub = hub }

    func bleDataOpened(generation: Int) {
        current?.peerClosed()
        let c = BLECarrier(generation: generation, queue: hub.queue)
        current = c
        hub.accept(c)
    }

    func bleDataBytes(_ bytes: [UInt8]) { current?.incoming(bytes) }

    func bleDataClosed() {
        current?.peerClosed()
        current = nil
    }
}
#endif
