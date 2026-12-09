import Contacts
import ContactsWire
import DataLink
import Foundation

/// Serves the "contacts" service on the data link. The PC opens an `interactive` channel for the
/// list and a `bulk` one for thumbnails; each starts with the PC's token and then stays open for
/// live changes (CNContactStoreDidChange). Registered at launch; while the feature is off a
/// channel gets `error {code: off}` and waits, so turning it on needs nothing from the PC.
final class ContactsServer: @unchecked Sendable {
    static let shared = ContactsServer()

    /// Called on the main thread with the number of open channels.
    var onSessionsChanged: ((Int) -> Void)?

    private let lock = NSLock()
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var on = false
    private var observer: NSObjectProtocol?
    private var debounce: DispatchWorkItem?

    var enabled: Bool {
        lock.lock(); defer { lock.unlock() }
        return on
    }

    var sessionCount: Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }

    /// Once, at launch.
    func register() {
        DataLink.shared.register(ContactsWire.service, highBandwidth: false) { [weak self] ch in
            await self?.serve(ch)
        }
        observer = NotificationCenter.default.addObserver(forName: .CNContactStoreDidChange, object: nil, queue: .main) { [weak self] _ in
            self?.storeChanged()
        }
    }

    func setEnabled(_ value: Bool) {
        lock.lock(); on = value; lock.unlock()
        wakeAll()
    }

    /// After a permission change or the app coming back: every channel checks again.
    func wakeAll() {
        lock.lock(); let all = Array(sessions.values); lock.unlock()
        all.forEach { $0.wake() }
    }

    /// Saves come in bursts (a sync from iCloud); one rescan per burst.
    private func storeChanged() {
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.wakeAll() }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: w)
    }

    private func serve(_ ch: DataChannel) async {
        let s = Session(ch, server: self)
        let id = ObjectIdentifier(s)
        lock.lock(); sessions[id] = s; let n = sessions.count; lock.unlock()
        notify(n)
        await s.run()
        lock.lock(); sessions[id] = nil; let m = sessions.count; lock.unlock()
        notify(m)
    }

    private func notify(_ n: Int) {
        DispatchQueue.main.async { self.onSessionsChanged?(n) }
    }
}

/// One PC channel: the list or the thumbnails, by the PC's first frame.
private final class Session: @unchecked Sendable {
    private let ch: DataChannel
    private unowned let server: ContactsServer
    private let wakes: AsyncStream<Void>
    private let wakeup: AsyncStream<Void>.Continuation

    init(_ ch: DataChannel, server: ContactsServer) {
        self.ch = ch
        self.server = server
        (wakes, wakeup) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func wake() { wakeup.yield() }

    func run() async {
        var reader = ContactsFrameReader()
        var first: (type: UInt8, flags: UInt8, payload: Data)?
        while first == nil {
            guard let d = try? await ch.receive() else { return }
            reader.push(d)
            do { first = try reader.next() } catch { ch.close(); return }
        }
        guard let hello = first, hello.type == ContactsWire.hello || hello.type == ContactsWire.photos else {
            ch.close()
            return
        }
        let photos = hello.type == ContactsWire.photos
        var token = ContactsToken(json: hello.payload)
        // the PC sends nothing more; the read ends with the channel
        let channel = ch
        let cont = wakeup
        Task {
            while (try? await channel.receive()) != nil {}
            cont.finish()
        }
        wakeup.yield()
        var initial = true
        var reported: String?
        for await _ in wakes {
            let problem: String?
            if !server.enabled {
                problem = "off"
            } else {
                do {
                    token = try await sync(photos: photos, from: token, initial: initial)
                    initial = false
                    problem = nil
                } catch ContactsError.denied {
                    problem = "denied"
                } catch {
                    break // the channel is gone
                }
            }
            if let p = problem, p != reported {
                let msg = p == "off" ? "Contacts is turned off in Tetherly on the phone." : "No access to Contacts."
                // the list channel reports; the thumbnail channel just waits
                if !photos { try? await ch.send(ContactsWire.json(ContactsWire.error, ["code": p, "msg": msg])) }
            }
            if problem != nil { initial = true }
            reported = problem
        }
        ch.close()
    }

    /// Runs the blocking sync on the kind's queue; sends wait for the channel's back pressure.
    private func sync(photos: Bool, from token: ContactsToken, initial: Bool) async throws -> ContactsToken {
        let src = ContactsSource.shared
        let ch = self.ch
        return try await withCheckedThrowingContinuation { c in
            (photos ? src.photoQueue : src.listQueue).async {
                let send: (Data) throws -> Void = { try Self.sendBlocking(ch, $0) }
                do {
                    let t = photos
                        ? try src.syncPhotos(from: token, initial: initial, send: send)
                        : try src.syncList(from: token, initial: initial, send: send)
                    c.resume(returning: t)
                } catch {
                    c.resume(throwing: error)
                }
            }
        }
    }

    /// Only on the source's queues (never a Swift concurrency thread).
    private static func sendBlocking(_ ch: DataChannel, _ d: Data) throws {
        final class Box: @unchecked Sendable { var error: Error? }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await ch.send(d) } catch { box.error = error }
            sem.signal()
        }
        sem.wait()
        if let e = box.error { throw e }
    }
}
