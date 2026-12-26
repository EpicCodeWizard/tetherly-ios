import Foundation

/// Pure logic over injected services; never touches the pasteboard.
public actor ControlAPI {
    /// How long a downloaded bundle is kept for `/receive/item/{n}` or the foreground apply.
    public static let keepSeconds: TimeInterval = 60
    public static let maxWaitSeconds = 10.0
    /// `/wait`: long enough for a large full fidelity transfer over Bluetooth.
    public static let maxRunWaitSeconds = 120.0
    /// Under the 60 s Shortcuts gives Get Contents of URL, so the shortcut gets the timeout reply.
    public static let defaultRunWaitSeconds = 55.0

    public struct PendingApply: Sendable, Equatable {
        public var items: [ClipItem]
        public var mode: BridgeMode
        public var ms: Int
    }

    private let router: any BridgeRouting
    private let settings: @Sendable () -> AppSettings
    private let runLog: RunLog
    private let now: @Sendable () -> Date
    private let makeID: @Sendable () -> String
    private let baseURL: String
    private let debug: DebugLog?

    private var lastReady: (items: [ClipItem], expires: Date)?
    private var pending: [String: (apply: PendingApply, expires: Date)] = [:]

    public init(router: any BridgeRouting, settings: @escaping @Sendable () -> AppSettings, runLog: RunLog,
                now: @escaping @Sendable () -> Date = { Date() },
                makeID: @escaping @Sendable () -> String = { String(UUID().uuidString.prefix(8)).lowercased() },
                baseURL: String = "http://127.0.0.1:\(ClipboardProtocol.localControlPort)",
                debug: DebugLog? = nil) {
        self.router = router; self.settings = settings; self.runLog = runLog
        self.now = now; self.makeID = makeID; self.baseURL = baseURL; self.debug = debug
    }

    public func handle(_ request: ControlRequest) async -> HTTPResponse {
        let path = request.path.count > 1 && request.path.hasSuffix("/") ? String(request.path.dropLast()) : request.path
        if let debug, debug.isEnabled, !path.hasPrefix("/debug") { await debug.record(request: request) }
        switch (request.method, path) {
        case ("GET", "/debug/log"):
            return await debugLog()
        case ("GET", "/debug/files"):
            return debugFiles()
        case ("GET", _) where path.hasPrefix("/debug/files/"):
            return debugFile(String(path.dropFirst("/debug/files/".count)))
        case ("GET", "/healthz"), ("HEAD", "/healthz"):
            return .json(.object([("status", .string("ok")), ("protocol", .int(Int64(ClipboardProtocol.version)))]))
        case ("POST", "/send"):
            return await send(request)
        case ("POST", "/receive"):
            return await receive(raw: ControlAPI.flag("raw", request))
        case ("GET", "/status"):
            return await status(request.query)
        case ("GET", "/bridge-status"):
            return await bridgeStatus()
        case ("GET", "/wait"):
            return await waitForRun(request.query)
        default:
            if request.method == "GET", path.hasPrefix("/receive/item/") {
                return item(String(path.dropFirst("/receive/item/".count)))
            }
            let known = ["/healthz", "/send", "/receive", "/status", "/bridge-status", "/wait"]
            if known.contains(path) || path.hasPrefix("/receive/item/") {
                return ControlAPI.error(.badRequest, "Method not allowed", http: 405)
            }
            return ControlAPI.error(.badRequest, "Unknown endpoint", http: 404)
        }
    }

    /// Takes the bundle for a foreground apply. Nil when unknown or expired.
    public func takePendingApply(_ id: String) -> PendingApply? {
        purge()
        return pending.removeValue(forKey: id)?.apply
    }

    /// An error reply: HTTP 200 (unless given) with status "error".
    public static func error(_ code: BridgeErrorCode, _ message: String, http: Int = 200) -> HTTPResponse {
        .json(.object([("status", .string("error")), ("error", .string(code.rawValue)), ("message", .string(message))]),
              status: http)
    }

    public static func errorResponse(for error: Error) -> HTTPResponse {
        switch error {
        case HTTPParseError.bodyTooLarge, MultipartError.tooLarge:
            return ControlAPI.error(.tooLarge, RouterError.tooLarge.message)
        case HTTPParseError.headTooLarge:
            return ControlAPI.error(.badRequest, "Request is too large")
        case HTTPParseError.unsupportedTransferEncoding:
            return ControlAPI.error(.badRequest, "Unsupported transfer encoding")
        default:
            return ControlAPI.error(.badRequest, "Bad request")
        }
    }

    // MARK: endpoints

    private func debugLog() async -> HTTPResponse {
        guard let debug, await debug.enabled else {
            return ControlAPI.error(.badRequest, "Debug log is off. Turn it on in Settings")
        }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = (try? enc.encode(await debug.snapshot())) ?? Data("[]".utf8)
        return HTTPResponse(status: 200, headers: [("Content-Type", "application/json; charset=utf-8"),
                                                   ("Cache-Control", "no-store")], body: .data(data))
    }

    private func debugFiles() -> HTTPResponse {
        guard TraceStore.shared.enabled else { return ControlAPI.error(.badRequest, "Debug log is off. Turn it on in Settings") }
        let names = TraceStore.shared.files().map(\.lastPathComponent).joined(separator: "\n")
        return HTTPResponse(status: 200, headers: [("Content-Type", "text/plain; charset=utf-8"), ("Cache-Control", "no-store")],
                            body: .data(Data(names.utf8)))
    }

    /// `name` is percent-encoded and may not contain a path.
    private func debugFile(_ encoded: String) -> HTTPResponse {
        guard TraceStore.shared.enabled, let dir = TraceStore.shared.directory else {
            return ControlAPI.error(.badRequest, "Debug log is off. Turn it on in Settings")
        }
        let name = encoded.removingPercentEncoding ?? encoded
        guard !name.isEmpty, !name.contains("/"), !name.contains(".."),
              let attrs = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path),
              let size = attrs[.size] as? UInt64 else {
            return ControlAPI.error(.badRequest, "No such trace file", http: 404)
        }
        return HTTPResponse(status: 200, headers: [("Content-Type", "text/plain; charset=utf-8"), ("Cache-Control", "no-store")],
                            body: .file(dir.appendingPathComponent(name), size: size))
    }

    private func send(_ request: ControlRequest) async -> HTTPResponse {
        let s = settings()
        if request.query["mode"] == "full" || formField("mode", request) == "full" || s.fullFidelity == .always {
            return await needsForeground("tetherly://send?full=1")
        }
        let items: [ClipItem]
        do {
            items = try ItemMapping.items(fromParts: request.parts)
        } catch {
            return ControlAPI.error(.badRequest, "Could not read the upload")
        }
        if items.isEmpty {
            // shape of what arrived (types, field names, sizes; never content) for debugging a shortcut
            let fields = request.parts.map { p in
                "\(p.name ?? "?")\(p.filename == nil ? "" : "(file)"):\(p.body.size)"
            }.joined(separator: ",")
            let ct = (request.contentType ?? "none").split(separator: ";").first.map(String.init) ?? "none"
            return .json(.object([("status", .string("error")), ("error", .string(BridgeErrorCode.badRequest.rawValue)),
                                  ("message", .string("Nothing to send")),
                                  ("detail", .string("body \(ct), \(request.body.count) bytes, fields [\(fields)]"))]))
        }
        if let debug, debug.isEnabled { await debug.record(items: items, source: "sent", title: "Items sent to the PC") }
        do {
            let outcome = try await router.send(items)
            let run = await runLog.record(kind: .send, status: "sent", mode: outcome.mode, items: outcome.items,
                                          bytes: Int64(outcome.bytes), utis: ControlAPI.utis(items), ms: outcome.ms, at: now())
            if ControlAPI.flag("quiet", request) {
                // empty on success: the shortcut acts only when the reply has a value (an error)
                return HTTPResponse(status: 200, headers: [("Content-Type", "text/plain; charset=utf-8"),
                                                           ("X-Tetherly-Status", "sent"),
                                                           ("X-Tetherly-Run", String(run.id))], body: .data(Data()))
            }
            return .json(.object([
                ("status", .string("sent")), ("items", .int(Int64(outcome.items))),
                ("mode", .string(outcome.mode.rawValue)), ("ms", .int(Int64(outcome.ms))), ("runId", .int(Int64(run.id))),
            ]))
        } catch {
            return await failure(error, kind: .send, utis: ControlAPI.utis(items))
        }
    }

    /// `?raw=1`: one text, URL or image item is answered with its bytes, so the shortcut needs no second request.
    private func receive(raw: Bool) async -> HTTPResponse {
        let bundle: ReceivedBundle
        do {
            bundle = try await router.receive(decide: { _ in true })
        } catch {
            return await failure(error, kind: .receive, utis: [])
        }
        purge()
        let items = bundle.items
        if let debug, debug.isEnabled { await debug.record(items: items, source: "received", title: "Items received from the PC") }
        if items.isEmpty {
            await runLog.record(kind: .receive, status: "empty", mode: bundle.mode, ms: bundle.ms, at: now())
            return .json(.object([("status", .string("empty"))]))
        }
        let s = settings()
        let listed = items.enumerated().compactMap { (i, item) in ItemMapping.bestNative(item).map { (i, $0) } }
        let foreground = bundle.summary.needsForeground
            || (bundle.summary.hasWindowsEntries && s.keepWindowsFormats == .always)
            || listed.isEmpty
        if foreground {
            let id = makeID()
            pending[id] = (PendingApply(items: items, mode: bundle.mode, ms: bundle.ms), now().addingTimeInterval(ControlAPI.keepSeconds))
            return await needsForeground("tetherly://receive?apply=\(id)")
        }
        lastReady = (items, now().addingTimeInterval(ControlAPI.keepSeconds))
        let bytes = listed.reduce(Int64(0)) { $0 + Int64($1.1.data.count) }
        let run = await runLog.record(kind: .receive, status: "ready", mode: bundle.mode, items: listed.count, bytes: bytes,
                                      utis: listed.map { $0.1.uti }, ms: bundle.ms, at: now())
        if raw, items.count == 1, listed.count == 1, ControlAPI.rawKinds.contains(ItemMapping.kind(of: listed[0].1)) {
            let rep = listed[0].1
            return HTTPResponse(status: 200, headers: [
                ("Content-Type", ItemMapping.mime(forUTI: rep.uti)),
                ("X-Tetherly-Status", "ready"),
                ("X-Tetherly-Kind", ItemMapping.kind(of: rep).rawValue),
                ("X-Tetherly-Run", String(run.id)),
            ], body: .data(rep.data))
        }
        let entries: [JSONValue] = listed.map { (index, rep) in
            .object([
                ("index", .int(Int64(index))),
                ("kind", .string(ItemMapping.kind(of: rep).rawValue)),
                ("uti", .string(rep.uti)),
                ("name", .optional(rep.name)),
                ("size", .int(Int64(rep.data.count))),
                ("url", .string("\(baseURL)/receive/item/\(index)")),
            ])
        }
        return .json(.object([
            ("status", .string("ready")), ("count", .int(Int64(listed.count))), ("items", .array(entries)),
            ("mode", .string(bundle.mode.rawValue)), ("ms", .int(Int64(bundle.ms))), ("runId", .int(Int64(run.id))),
        ]))
    }

    private func item(_ raw: String) -> HTTPResponse {
        purge()
        guard let n = Int(raw), n >= 0 else { return ControlAPI.error(.badRequest, "Bad item number") }
        guard let ready = lastReady else { return ControlAPI.error(.badRequest, "Nothing received. Run receive again") }
        guard n < ready.items.count, let rep = ItemMapping.bestNative(ready.items[n]) else {
            return ControlAPI.error(.badRequest, "No such item")
        }
        var headers: [(String, String)] = [("Content-Type", ItemMapping.mime(forUTI: rep.uti))]
        if let name = rep.name { headers.append(("Content-Disposition", ControlAPI.contentDisposition(name))) }
        return HTTPResponse(status: 200, headers: headers, body: .data(rep.data))
    }

    private func status(_ query: [String: String]) async -> HTTPResponse {
        let wait = min(ControlAPI.maxWaitSeconds, max(0, Double(query["wait"] ?? "") ?? 0))
        let since: Int
        if let raw = query["since"], let v = Int(raw) { since = v } else if wait > 0 { since = await runLog.latestID() } else { since = -1 }
        var run = await runLog.wait(newerThan: since, timeout: .milliseconds(Int64(wait * 1000)))
        if run == nil { run = await runLog.latest() }
        guard let run else {
            return .json(.object([("status", .string("none")), ("runId", .int(0))]))
        }
        return .json(ControlAPI.json(run))
    }

    /// Answers only once the foreground run a shortcut opened with `tetherly://...&run=<run>` is done,
    /// so the shortcut can go to the Home Screen right after.
    private func waitForRun(_ query: [String: String]) async -> HTTPResponse {
        guard let tag = query["run"], !tag.isEmpty else { return ControlAPI.error(.badRequest, "Missing run") }
        let seconds = min(ControlAPI.maxRunWaitSeconds, max(0, Double(query["timeout"] ?? "") ?? ControlAPI.defaultRunWaitSeconds))
        guard let run = await runLog.wait(tag: tag, timeout: .milliseconds(Int64(seconds * 1000))) else {
            return ControlAPI.error(.timeout, "Tetherly did not finish in time")
        }
        return .json(ControlAPI.json(run))
    }

    private func bridgeStatus() async -> HTTPResponse {
        let r = await router.status()
        var pairs: [(String, JSONValue)] = [
            ("status", .string(r.reachable ? "ok" : "error")),
            ("reachable", .bool(r.reachable)),
            ("mode", .optional(r.mode?.rawValue)),
            ("pcName", .optional(r.pcName)),
            ("protocol", r.protocol.map { .int(Int64($0)) } ?? .null),
            ("capabilities", .array(r.capabilities.map { .string($0) })),
        ]
        if !r.reachable {
            pairs.insert(("error", .string(r.message == RouterError.busy.message ? BridgeErrorCode.busy.rawValue : BridgeErrorCode.noPC.rawValue)), at: 1)
            pairs.append(("message", .string(r.message ?? "PC not reachable")))
        }
        return .json(.object(pairs))
    }

    // MARK: helpers

    private func needsForeground(_ url: String) async -> HTTPResponse {
        let since = await runLog.latestID()
        return .json(.object([("status", .string("needs_foreground")), ("url", .string(url)), ("since", .int(Int64(since)))]))
    }

    private func failure(_ error: Error, kind: RunRecord.Kind, utis: [String]) async -> HTTPResponse {
        let e = BridgeRouter.routerError(error)
        await runLog.record(kind: kind, status: "error", utis: utis, message: e.message, at: now())
        return ControlAPI.error(e.code, e.message)
    }

    static let rawKinds: Set<ItemKind> = [.text, .url, .image]

    static func flag(_ name: String, _ request: ControlRequest) -> Bool {
        let v = (request.query[name] ?? field(name, request) ?? "").lowercased()
        return v == "1" || v == "true" || v == "yes"
    }

    private func formField(_ name: String, _ request: ControlRequest) -> String? { ControlAPI.field(name, request) }

    static func field(_ name: String, _ request: ControlRequest) -> String? {
        guard let part = request.parts.first(where: { $0.name == name && $0.filename == nil }),
              case let .data(d) = part.body else { return nil }
        return String(decoding: d, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func purge() {
        let t = now()
        if let r = lastReady, r.expires <= t { lastReady = nil }
        pending = pending.filter { $0.value.expires > t }
    }

    static func utis(_ items: [ClipItem]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for rep in items.flatMap(\.representations) where seen.insert(rep.uti).inserted { out.append(rep.uti) }
        return out
    }

    static func json(_ run: RunRecord) -> JSONValue {
        let status = run.status == "sent-full-fidelity" ? "sent" : run.status
        var pairs: [(String, JSONValue)] = [
            ("status", .string(status)), ("kind", .string(run.kind.rawValue)), ("runId", .int(Int64(run.id))),
            ("ms", .int(Int64(run.ms))), ("items", .int(Int64(run.items))), ("mode", .optional(run.mode?.rawValue)),
        ]
        if run.status == "sent-full-fidelity" { pairs.append(("fullFidelity", .bool(true))) }
        if let m = run.message { pairs.append(("message", .string(m))) }
        return .object(pairs)
    }

    /// `attachment` with an ASCII fallback and an RFC 5987 UTF-8 name.
    static func contentDisposition(_ name: String) -> String {
        let ascii = String(name.unicodeScalars.map { $0.isASCII && $0 != "\"" && $0 != "\\" && $0.value >= 0x20 ? Character($0) : "_" })
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
        allowed.insert(charactersIn: "!#$&+-.^_`|~")
        let encoded = name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ascii
        return "attachment; filename=\"\(ascii)\"; filename*=UTF-8''\(encoded)"
    }
}
