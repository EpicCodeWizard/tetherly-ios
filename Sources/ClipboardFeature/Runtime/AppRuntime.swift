import Foundation
import Combine
import UIKit
import ClipBridgeKit
import L10n

/// Main-actor isolated: every @Published change and every result is delivered on the main thread.
@MainActor
final class AppRuntime: ObservableObject {
    static let shared = AppRuntime()

    @Published private(set) var serverRunning = false {
        didSet { if serverRunning != oldValue { Heartbeat.update(running: serverRunning && featureEnabled) } }
    }
    @Published private(set) var keepAliveRunning = false
    @Published private(set) var cachedMode: BridgeMode?
    @Published private(set) var pairing: PairingRecord?
    @Published private(set) var profiles: [PairingProfile] = []
    @Published private(set) var activeProfileID: UUID?
    /// Set when more than one profile answered; the UI asks the user to pick. The first choice is already in use.
    /// Nothing sets it now that the data link reaches the PC on any network.
    @Published var profileChoice: [PairingProfile]?
    @Published private(set) var recentRuns: [RunRecord] = []
    @Published var settings = AppSettings() {
        didSet {
            guard settings != oldValue else { return }
            settingsBox.set(settings)
            Defaults.saveSettings(settings)
        }
    }

    /// Debug log entries, newest last. Empty while the debug log is off.
    @Published private(set) var debugEntries: [DebugEntry] = []
    /// Opt-in: keeps request bodies and clipboard contents on this phone (Settings > Debug log).
    @Published var debugEnabled: Bool {
        didSet {
            guard debugEnabled != oldValue else { return }
            UserDefaults.standard.set(debugEnabled, forKey: Self.debugKey)
            let on = debugEnabled
            TraceStore.shared.setEnabled(on)
            if !on { TraceStore.shared.clear() }
            Task { await debugLog.setEnabled(on) }
        }
    }
    private static let debugKey = "debug.requestLog.v1"
    let debugLog: DebugLog

    static let traceDirectory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Request logs", isDirectory: true)

    func clearDebugLog() {
        TraceStore.shared.clear()
        Task { await debugLog.clear() }
    }

    private let settingsBox: Locked<AppSettings>
    private let pairingBox: Locked<PairingRecord?>
    private let runLog: RunLog
    private let router: BridgeRouter
    private let hold: WiredHold
    private var holdOp: Task<Void, Never>?
    private let api: ControlAPI
    private var server: ControlServer!
    private var keepAlive: AudioKeepAlive!
    private var foregroundObserver: NSObjectProtocol?

    private init() {
        let storedSettings = Defaults.loadSettings()
        let storedProfiles = PairingKeychain.loadProfiles()
        let savedActive = Defaults.store.string(forKey: Defaults.activeProfileKey).flatMap(UUID.init(uuidString:))
        let activeID = storedProfiles.first(where: { $0.id == savedActive })?.id ?? storedProfiles.first?.id
        let storedPairing = storedProfiles.first(where: { $0.id == activeID })?.record
        let storedRuns = Defaults.loadRuns()
        let sBox = Locked(storedSettings)
        let pBox = Locked(storedPairing)
        settingsBox = sBox
        pairingBox = pBox

        // these callbacks only fire after init, when `shared` exists; runs persist on a utility queue,
        // newest list only, so saving never delays the shortcut's reply
        let pendingRuns = Locked<[RunRecord]?>(nil)
        let persistQueue = DispatchQueue(label: "com.epiccodewizard.clipbridge.runs", qos: .utility)
        let log = RunLog(records: storedRuns) { runs in
            pendingRuns.set(runs)
            persistQueue.async {
                if let latest = pendingRuns.exchange(nil) { Defaults.saveRuns(latest) }
            }
            Task { @MainActor in
                let rt = AppRuntime.shared
                if (runs.last?.id ?? 0) >= (rt.recentRuns.last?.id ?? 0) { rt.recentRuns = runs }
            }
        }
        let cache = DefaultsModeCache { mode in
            Task { @MainActor in AppRuntime.shared.cachedMode = mode }
        }
        // the PC's "clipboard" channel on the data link replaces the 47431 listener and the
        // wireless HTTP client: the link itself picks the cable, Wi-Fi or Bluetooth
        let acceptor = DataLinkAcceptor()
        let wiredHold = WiredHold(acceptor: acceptor, pairing: { pBox.get() })
        hold = wiredHold
        let wired = WiredLink(acceptor: acceptor, pairing: { pBox.get() }, hold: wiredHold)
        let r = BridgeRouter(wired: wired, wireless: NoLink(), cache: cache)
        let debugOn = UserDefaults.standard.bool(forKey: Self.debugKey)
        TraceStore.shared.configure(directory: Self.traceDirectory, enabled: debugOn)
        let dbg = DebugLog(enabled: debugOn) { entries in
            Task { @MainActor in AppRuntime.shared.debugEntries = entries }
        }
        debugLog = dbg
        debugEnabled = debugOn
        runLog = log
        router = r
        api = ControlAPI(router: r, settings: { sBox.get() }, runLog: log, debug: dbg)

        settings = storedSettings
        pairing = storedPairing
        profiles = storedProfiles
        activeProfileID = activeID
        recentRuns = storedRuns
        cachedMode = cache.load()

        server = ControlServer(api: api) { [weak self] running in self?.serverRunning = running }
        keepAlive = AudioKeepAlive { [weak self] running in self?.keepAliveRunning = running }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let rt = AppRuntime.shared
                rt.start()
                // back in the foreground: ask an older PC again for the held link
                if rt.featureEnabled { rt.holdStep { await $0.kick() } }
            }
        }
    }

    /// True while the Clipboard switch is on; every start path (launch, foreground, URLs) is a no-op while off.
    var featureEnabled = false

    /// Idempotent.
    func start() {
        guard featureEnabled else { return }
        keepAlive.start()
        server.start()
        holdStep { await $0.start() }
        if serverRunning { Heartbeat.update(running: true) }
    }

    /// The Clipboard switch went off. Stopping the server deletes the heartbeat file, so the shortcuts see
    /// "not running".
    func stop() {
        featureEnabled = false
        server.stop()
        keepAlive.stop()
        holdStep { await $0.stop() }
        Heartbeat.update(running: false)
    }

    /// Runs hold changes in order (a stop right after a start must not be overtaken).
    private func holdStep(_ op: @escaping @Sendable (WiredHold) async -> Void) {
        let prev = holdOp
        let h = hold
        holdOp = Task {
            await prev?.value
            await op(h)
        }
    }

    /// clipbridge://start: brings the server and keep-alive up, then goes back to the Home Screen
    /// (suspend, the process keeps running) so the shortcut carries on with the app in the background.
    func startThenBackground() {
        start()
        Task { @MainActor in
            let deadline = Date().addingTimeInterval(3)
            while !(serverRunning && keepAliveRunning) && Date() < deadline {
                try? await Task.sleep(for: .milliseconds(30))
            }
            Log.info("start url: server \(serverRunning), keep-alive \(keepAliveRunning), suspending")
            AppSuspender.suspend()
        }
    }

    func handle(url: URL) {
        guard url.scheme?.lowercased() == PairingURL.scheme else { return }
        let query = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { first, _ in first })
        start()
        // a listener that failed while the app was suspended is replaced now, not after its back-off
        if featureEnabled { holdStep { await $0.kick() } }
        switch url.host?.lowercased() {
        case "start":
            Log.info("url start")
            startThenBackground()
        case "send":
            Task { await self.foregroundSend() }
        case "receive":
            if let id = query["apply"], !id.isEmpty {
                Task { await self.foregroundApply(id) }
            } else {
                // cold start from a shortcut: receive here and write the clipboard, no Wait and no HTTP call
                Task { await self.foregroundReceive() }
            }
        case "pair":
            do { try pair(with: url) } catch { Log.error("pair url rejected") }
        default:
            Log.info("url ignored")
        }
    }

    func pair(with url: URL) throws {
        let record = try PairingURL.parse(url)
        let (list, id) = ProfileList.upsert(record, into: profiles)
        guard PairingKeychain.saveProfiles(list) else { throw RuntimeError.keychain }
        profiles = list
        activate(id)
        Log.info("paired, \(list.count) profiles")
    }

    func selectProfile(_ id: UUID) {
        guard profiles.contains(where: { $0.id == id }) else { return }
        activate(id)
        profileChoice = nil
    }

    func renameProfile(_ id: UUID, to name: String) {
        guard let i = profiles.firstIndex(where: { $0.id == id }) else { return }
        var list = profiles
        list[i].name = ProfileList.cleanName(name, for: list[i], in: list)
        guard PairingKeychain.saveProfiles(list) else { return }
        profiles = list
    }

    func removeProfile(_ id: UUID) {
        let list = profiles.filter { $0.id != id }
        if list.isEmpty { forgetPairing(); return }
        guard PairingKeychain.saveProfiles(list) else { return }
        profiles = list
        if activeProfileID == id { activate(list[0].id) }
        profileChoice = profileChoice?.filter { $0.id != id }
        if (profileChoice?.count ?? 0) < 2 { profileChoice = nil }
    }

    func forgetPairing() {
        PairingKeychain.deleteAll()
        Defaults.store.removeObject(forKey: Defaults.activeProfileKey)
        profiles = []
        activeProfileID = nil
        profileChoice = nil
        pairingBox.set(nil)
        pairing = nil
        Log.info("pairing forgotten")
    }

    private func activate(_ id: UUID) {
        guard let p = profiles.first(where: { $0.id == id }) else { return }
        activeProfileID = id
        Defaults.store.set(id.uuidString, forKey: Defaults.activeProfileKey)
        pairingBox.set(p.record)
        pairing = p.record
    }

    func testConnection() async -> BridgeStatusResult {
        await router.status()
    }

    // MARK: foreground paths

    @MainActor
    private func foregroundSend() async {
        let started = Date()
        // on a cold start the PC's link comes up while the pasteboard is read
        let h = hold
        let linkUp = Task { await h.waitForLink(timeout: Self.coldLinkWait) }
        let items = await PasteboardBridge.read()
        await linkUp.value
        await debugLog.record(items: items, source: "pasteboard read",
                              title: "Full fidelity send: what the app read and sends to the PC")
        TraceStore.shared.writeItems(items, title: "pasteboard read for full fidelity send")
        let utis = Self.utis(items)
        guard !items.isEmpty else {
            await runLog.record(kind: .send, status: "error", ms: Self.ms(since: started), message: L("clipboard.runtime.clipboardEmpty"))
            return
        }
        do {
            let out = try await router.send(items)
            await runLog.record(kind: .send, status: "sent-full-fidelity", mode: out.mode, items: out.items,
                                bytes: Int64(out.bytes), utis: utis, ms: Self.ms(since: started))
            Log.info("full send: \(out.items) items, \(out.bytes) bytes, \(out.mode.rawValue)")
        } catch {
            let e = BridgeRouter.routerError(error)
            await runLog.record(kind: .send, status: "error", utis: utis, ms: Self.ms(since: started), message: e.message)
            Log.error("full send failed: \(e.code.rawValue)")
        }
    }

    @MainActor
    private func foregroundApply(_ id: String) async {
        let started = Date()
        guard let pending = await api.takePendingApply(id) else {
            await runLog.record(kind: .receive, status: "error", message: L("clipboard.runtime.receiveExpired"))
            return
        }
        PasteboardBridge.write(pending.items)
        await debugLog.record(items: pending.items, source: "pasteboard write",
                              title: "Full fidelity receive: what the app wrote to the clipboard")
        TraceStore.shared.writeItems(pending.items, title: "pasteboard write for full fidelity receive")
        let bytes = pending.items.reduce(Int64(0)) { acc, item in acc + item.representations.reduce(0) { $0 + Int64($1.data.count) } }
        await runLog.record(kind: .receive, status: "done", mode: pending.mode, items: pending.items.count, bytes: bytes,
                            utis: Self.utis(pending.items), ms: pending.ms + Self.ms(since: started))
        Log.info("applied \(pending.items.count) items, \(bytes) bytes")
    }

    /// What Universal Receive opens when the app was not running.
    @MainActor
    private func foregroundReceive() async {
        let started = Date()
        await hold.waitForLink(timeout: Self.coldLinkWait)
        do {
            let bundle = try await router.receive(decide: { _ in true })
            guard !bundle.items.isEmpty else {
                await runLog.record(kind: .receive, status: "empty", mode: bundle.mode, ms: Self.ms(since: started))
                return
            }
            PasteboardBridge.write(bundle.items)
            await debugLog.record(items: bundle.items, source: "pasteboard write",
                                  title: "Receive on start: what the app wrote to the clipboard")
            TraceStore.shared.writeItems(bundle.items, title: "pasteboard write for receive on start")
            let bytes = bundle.items.reduce(Int64(0)) { acc, item in acc + item.representations.reduce(0) { $0 + Int64($1.data.count) } }
            await runLog.record(kind: .receive, status: "done", mode: bundle.mode, items: bundle.items.count, bytes: bytes,
                                utis: Self.utis(bundle.items), ms: Self.ms(since: started))
            Log.info("received on start: \(bundle.items.count) items, \(bytes) bytes")
        } catch {
            let e = BridgeRouter.routerError(error)
            await runLog.record(kind: .receive, status: "error", ms: Self.ms(since: started), message: e.message)
            Log.error("receive on start failed: \(e.code.rawValue)")
        }
    }

    /// How long a cold-start transfer waits for the PC's channel on the data link.
    static let coldLinkWait: Duration = .milliseconds(1500)

    // MARK: helpers

    private static func ms(since d: Date) -> Int { Int(Date().timeIntervalSince(d) * 1000) }

    private static func utis(_ items: [ClipItem]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for rep in items.flatMap(\.representations) where seen.insert(rep.uti).inserted { out.append(rep.uti) }
        return out
    }
}

/// The wireless HTTP path is gone: the data link carries the clipboard on every transport.
private struct NoLink: BridgeLink {
    let mode = BridgeMode.wireless
    func probe(intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)? { nil }
}

enum RuntimeError: LocalizedError {
    case keychain
    var errorDescription: String? {
        switch self {
        case .keychain: return L("clipboard.runtime.saveFailed")
        }
    }
}

/// Documents/heartbeat.txt, visible to Shortcuts through Files. Rewritten every 0.5 s while the server
/// listens and deleted when it stops, so a shortcut can check it with Get File (Error If Not Found off)
/// instead of a URL call that would abort the run.
enum Heartbeat {
    static let interval: Duration = .milliseconds(500)
    static let file: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("heartbeat.txt")
    private static let writer = HeartbeatWriter(path: file.path)

    /// What the shortcuts check: the file exists and is under 2 s old.
    static func isFresh() -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attrs[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(modified) < 2
    }

    /// Starts the beat (writes at once) or stops it and deletes the file. Idempotent.
    static func update(running: Bool) {
        if running { writer.start() } else { writer.stop() }
    }
}

final class HeartbeatWriter: @unchecked Sendable {
    private let path: String
    private let queue = DispatchQueue(label: "com.epiccodewizard.clipbridge.heartbeat", qos: .utility)
    // Confined to `queue`.
    private var timer: DispatchSourceTimer?
    private var fd: Int32 = -1
    private var length = 0

    init(path: String) { self.path = path }

    func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            beat()
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500), leeway: .milliseconds(100))
            t.setEventHandler { [weak self] in self?.beat() }
            t.resume()
            timer = t
        }
    }

    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            closeFile()
            unlink(path)
        }
    }

    private func closeFile() {
        if fd >= 0 { close(fd) }
        fd = -1
        length = 0
    }

    private func beat() {
        if fd >= 0 {
            var st = stat()
            if fstat(fd, &st) != 0 || st.st_nlink == 0 { closeFile() }
        }
        if fd < 0 {
            fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
            guard fd >= 0 else { return }
        }
        let line = Array("running \(Int(Date().timeIntervalSince1970))\n".utf8)
        let n = line.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) }
        if n != line.count { closeFile(); return }
        if line.count < length { _ = ftruncate(fd, off_t(line.count)) }
        length = line.count
    }
}
