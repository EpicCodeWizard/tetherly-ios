import Foundation
import UIKit
import ClipboardCore
import L10n

/// Main-actor isolated: every result is delivered on the main thread.
@MainActor
final class AppRuntime {
    static let shared = AppRuntime()

    private var profiles: [PairingProfile] = []

    /// Opt-in request log (UserDefaults `debug.requestLog.v1`): keeps request bodies and clipboard contents on this phone.
    private static let debugKey = "debug.requestLog.v1"
    let debugLog: DebugLog

    static let traceDirectory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Request logs", isDirectory: true)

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
        // newest list only, so saving never delays a reply
        let pendingRuns = Locked<[RunRecord]?>(nil)
        let persistQueue = DispatchQueue(label: "com.tetherly.dev.clipboard.runs", qos: .utility)
        let log = RunLog(records: storedRuns) { runs in
            pendingRuns.set(runs)
            persistQueue.async {
                if let latest = pendingRuns.exchange(nil) { Defaults.saveRuns(latest) }
            }
        }
        let cache = DefaultsModeCache { _ in }
        // the PC's "clipboard" channel on the data link: the link itself picks the cable, Wi-Fi or Bluetooth
        let acceptor = DataLinkAcceptor()
        let wiredHold = WiredHold(acceptor: acceptor, pairing: { pBox.get() })
        hold = wiredHold
        let wired = WiredLink(acceptor: acceptor, pairing: { pBox.get() }, hold: wiredHold)
        let r = BridgeRouter(wired: wired, wireless: NoLink(), cache: cache)
        let debugOn = UserDefaults.standard.bool(forKey: Self.debugKey)
        TraceStore.shared.configure(directory: Self.traceDirectory, enabled: debugOn)
        let dbg = DebugLog(enabled: debugOn) { _ in }
        debugLog = dbg
        runLog = log
        router = r
        api = ControlAPI(router: r, settings: { sBox.get() }, runLog: log, debug: dbg)

        profiles = storedProfiles

        server = ControlServer(api: api) { _ in }
        keepAlive = AudioKeepAlive { _ in }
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
    }

    /// The Clipboard switch went off.
    func stop() {
        featureEnabled = false
        server.stop()
        keepAlive.stop()
        holdStep { await $0.stop() }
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

    func handle(url: URL) {
        guard url.scheme?.lowercased() == PairingURL.scheme else { return }
        let query = Dictionary(
            (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
            uniquingKeysWith: { first, _ in first })
        start()
        // a listener that failed while the app was suspended is replaced now, not after its back-off
        if featureEnabled { holdStep { await $0.kick() } }
        switch url.host?.lowercased() {
        case "send":
            Task { await self.foregroundSend() }
        case "receive":
            if let id = query["apply"], !id.isEmpty {
                Task { await self.foregroundApply(id) }
            } else {
                // cold start: receive here and write the clipboard, no Wait and no HTTP call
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

    func forgetPairing() {
        PairingKeychain.deleteAll()
        Defaults.store.removeObject(forKey: Defaults.activeProfileKey)
        profiles = []
        pairingBox.set(nil)
        Log.info("pairing forgotten")
    }

    private func activate(_ id: UUID) {
        guard let p = profiles.first(where: { $0.id == id }) else { return }
        Defaults.store.set(id.uuidString, forKey: Defaults.activeProfileKey)
        pairingBox.set(p.record)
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

    #if APP_INTENTS
    // MARK: App Intents (Get Clipboard, Set Clipboard)

    /// An intent can start the whole app, data link included, so it waits longer than a URL open.
    static let intentLinkWait: Duration = .seconds(3)

    /// Set Clipboard. `path` says where the items came from, for the log.
    func intentSend(_ items: [ClipItem], path: String) async throws {
        let started = Date()
        await holdOp?.value
        await hold.waitForLink(timeout: Self.intentLinkWait)
        await debugLog.record(items: items, source: "intent send", title: "Set Clipboard (\(path)): what the app sends to the PC")
        let utis = Self.utis(items)
        do {
            let out = try await router.send(items)
            await runLog.record(kind: .send, status: "sent-full-fidelity", mode: out.mode, items: out.items,
                                bytes: Int64(out.bytes), utis: utis, ms: Self.ms(since: started))
            Log.info("intent send (\(path)): \(out.items) items, \(out.bytes) bytes, \(out.mode.rawValue)")
        } catch {
            let e = BridgeRouter.routerError(error)
            await runLog.record(kind: .send, status: "error", utis: utis, ms: Self.ms(since: started), message: e.message)
            Log.error("intent send (\(path)) failed: \(e.code.rawValue)")
            throw ClipboardIntentError(e.message)
        }
    }

    /// Get Clipboard: the PC's clipboard, not yet written. Throws when it is empty.
    func intentReceive() async throws -> (items: [ClipItem], mode: BridgeMode, started: Date) {
        let started = Date()
        await holdOp?.value
        await hold.waitForLink(timeout: Self.intentLinkWait)
        let bundle: ReceivedBundle
        do {
            bundle = try await router.receive(decide: { _ in true })
        } catch {
            let e = BridgeRouter.routerError(error)
            await runLog.record(kind: .receive, status: "error", ms: Self.ms(since: started), message: e.message)
            Log.error("intent receive failed: \(e.code.rawValue)")
            throw ClipboardIntentError(e.message)
        }
        guard !bundle.items.isEmpty else {
            await runLog.record(kind: .receive, status: "empty", mode: bundle.mode, ms: Self.ms(since: started))
            throw ClipboardIntentError(L("clipboard.statusText.run.empty"))
        }
        return (bundle.items, bundle.mode, started)
    }

    /// Logs a Get Clipboard write. `path` says where it was written, for the log.
    func intentDidWrite(_ items: [ClipItem], mode: BridgeMode, started: Date, path: String) async {
        await debugLog.record(items: items, source: "pasteboard write", title: "Get Clipboard (\(path)): what the app wrote to the clipboard")
        let bytes = items.reduce(Int64(0)) { acc, item in acc + item.representations.reduce(0) { $0 + Int64($1.data.count) } }
        await runLog.record(kind: .receive, status: "done", mode: mode, items: items.count, bytes: bytes,
                            utis: Self.utis(items), ms: Self.ms(since: started))
        Log.info("intent receive (\(path)): \(items.count) items, \(bytes) bytes")
    }

    func intentFailed(kind: RunRecord.Kind, message: String) async {
        await runLog.record(kind: kind, status: "error", message: message)
    }
    #endif

    // MARK: helpers

    private static func ms(since d: Date) -> Int { Int(Date().timeIntervalSince(d) * 1000) }

    private static func utis(_ items: [ClipItem]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for rep in items.flatMap(\.representations) where seen.insert(rep.uti).inserted { out.append(rep.uti) }
        return out
    }
}

/// No wireless HTTP path: the data link carries the clipboard on every transport.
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
