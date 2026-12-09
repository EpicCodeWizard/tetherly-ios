import DataLink
import Foundation
import PhotosWire

/// Serves the "photos" service on the data link. Registered at launch so the PC learns of it;
/// while the feature is off every request gets an `off` error instead of hanging.
final class PhotosServer: @unchecked Sendable {
    static let shared = PhotosServer()

    /// Called on the main thread with the number of PC channels.
    var onSessionsChanged: ((Int) -> Void)?

    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var on = false

    var enabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return on
    }

    var sessionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }

    private init() {
        Library.shared.onChange = { [weak self] msg in self?.broadcast(msg) }
    }

    /// Once, at launch. Not high bandwidth: thumbnails and originals work over Bluetooth, slowly.
    func register() {
        DataLink.shared.register(PhotosWire.service, highBandwidth: false) { [weak self] ch in
            await self?.serve(ch)
        }
    }

    func setEnabled(_ value: Bool) {
        lock.lock(); on = value; lock.unlock()
        if value {
            Library.shared.queue.async { Library.shared.reset() }
        }
    }

    private func serve(_ ch: DataChannel) async {
        let s = Session(ch)
        let id = ObjectIdentifier(s)
        lock.lock(); sessions[id] = s; let n = sessions.count; lock.unlock()
        notify(n)
        await s.serve()
        lock.lock(); sessions[id] = nil; let m = sessions.count; lock.unlock()
        notify(m)
    }

    private func notify(_ n: Int) {
        DispatchQueue.main.async { self.onSessionsChanged?(n) }
    }

    private func broadcast(_ msg: [String: Any]) {
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        for s in all where s.alive && s.subscribed { s.reply(msg) }
    }
}
