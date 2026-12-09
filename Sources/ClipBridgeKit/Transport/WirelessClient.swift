import Foundation

/// Phone-side client of the PC's wireless HTTP API. Errors are `BridgeError`.
public struct WirelessClient: Sendable {
    public static let framesContentType = "application/vnd.clipbridge.frames"
    public static let captureHeader = "X-ClipBridge-Capture"
    public static let expectContinueThreshold: UInt64 = 1 << 20

    public let pairing: PairingRecord
    public let http: any HTTPTransport
    public var timeouts: Timeouts
    public var limits: FrameLimits

    public init(pairing: PairingRecord, http: any HTTPTransport, timeouts: Timeouts = Timeouts(),
                limits: FrameLimits = .standard) {
        self.pairing = pairing; self.http = http; self.timeouts = timeouts; self.limits = limits
    }

    public var baseURL: URL {
        let h = pairing.host.contains(":") && !pairing.host.hasPrefix("[") ? "[\(pairing.host)]" : pairing.host
        return URL(string: "http://\(h):\(pairing.port)")!
    }

    private func url(_ path: String, query: String? = nil) -> URL {
        var s = baseURL.absoluteString + path
        if let query { s += "?" + query }
        return URL(string: s)!
    }

    private var auth: [String: String] { ["Authorization": "Bearer \(pairing.token)"] }

    /// `GET /status`. A failed connection or Wired mode (503) is `noPC`.
    public func status(timeout: Duration? = nil) async throws -> StatusReply {
        let req = HTTPRequestSpec(method: "GET", url: url("/status"), headers: auth, timeout: timeout ?? timeouts.probe)
        let res = try await perform(req, unreachable: .noPC)
        guard res.status == 200 else { throw Self.httpError(res) }
        let data = try body(res)
        do { return try StatusReply.decode(data) } catch { throw BridgeError.protocolError(error) }
    }

    /// `POST /bundle`; returns the item count the PC applied.
    @discardableResult
    public func sendBundle(_ items: [ClipItem]) async throws -> Int {
        do { try BundleEncoder.check(items, limits: limits) } catch { throw BridgeError.protocolError(error) }
        let bytes = BundleManifest(items: items).totalBytes
        var headers = auth
        headers["Content-Type"] = Self.framesContentType
        // lets the server's early 413 arrive before a large body streams into a reset connection
        if bytes > Self.expectContinueThreshold { headers["Expect"] = "100-continue" }
        let req = HTTPRequestSpec(method: "POST", url: url("/bundle"), headers: headers,
                                  body: .data(BundleEncoder.encode(items)),
                                  timeout: timeouts.totalBudget(forBytes: bytes))
        let res = try await perform(req, unreachable: .io("request failed"))
        guard res.status == 200 else { throw Self.httpError(res) }
        struct Reply: Decodable { var ok: Bool?; var items: Int? }
        let r = try? JSONDecoder().decode(Reply.self, from: try body(res))
        return r?.items ?? BundleManifest(items: items).itemCount
    }

    /// An empty PC clipboard (204) gives an empty manifest.
    public func fetchManifest() async throws -> (BundleManifest, captureID: String?) {
        var headers = auth
        headers["Accept"] = Self.framesContentType
        let req = HTTPRequestSpec(method: "GET", url: url("/bundle/manifest"), headers: headers, timeout: timeouts.total)
        let res = try await perform(req, unreachable: .io("request failed"))
        if res.status == 204 { return (.empty, nil) }
        guard res.status == 200 else { throw Self.httpError(res) }
        do {
            let frames = try FrameDecoder.decodeAll(try body(res), limits: limits)
            try SessionValidator.validate(frames, context: .manifestBody, limits: limits)
            return (try BundleManifest(decoding: frames[0].payload), res.header(Self.captureHeader))
        } catch let e as ProtocolError {
            throw BridgeError.protocolError(e)
        }
    }

    /// An empty PC clipboard (204) gives no items.
    public func fetchBundle(captureID: String? = nil) async throws -> [ClipItem] {
        var headers = auth
        headers["Accept"] = Self.framesContentType
        let query = captureID.map { "capture=" + PairingURL.encode($0) }
        let req = HTTPRequestSpec(method: "GET", url: url("/bundle", query: query), headers: headers,
                                  timeout: timeouts.totalBudget(forBytes: limits.maxSession))
        let res = try await perform(req, unreachable: .io("request failed"))
        // the capture is kept 30 s; after that the server answers 404, so take a fresh one
        if res.status == 404, captureID != nil { return try await fetchBundle(captureID: nil) }
        if res.status == 204 { return [] }
        guard res.status == 200 else { throw Self.httpError(res) }
        do {
            var dec = FrameDecoder(limits: limits)
            dec.append(try body(res))
            var asm = BundleAssembler(limits: limits)
            while let f = try dec.next() {
                if try asm.consume(f) { break }
            }
            guard asm.isComplete else { throw ProtocolError(nil, "bundle ended before END") }
            if try dec.next() != nil { throw ProtocolError(.sequence, "frame after END") }
            try dec.finish()
            return asm.items
        } catch let e as ProtocolError {
            throw BridgeError.protocolError(e)
        }
    }

    private func body(_ res: HTTPResponseSpec) throws -> Data {
        do { return try res.bodyData() } catch { throw BridgeError.io("response body unreadable") }
    }

    private func perform(_ req: HTTPRequestSpec, unreachable: BridgeError) async throws -> HTTPResponseSpec {
        do {
            return try await http.send(req)
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            if let b = error as? BridgeError { throw b }
            throw unreachable
        }
    }

    static func httpError(_ res: HTTPResponseSpec) -> BridgeError {
        struct E: Decodable { var error: String?; var message: String? }
        let e = try? JSONDecoder().decode(E.self, from: (try? res.bodyData()) ?? Data())
        let msg = e?.message ?? ""
        switch res.status {
        case 401: return .auth
        case 503: return .noPC
        case 413: return .pcError(.tooLarge, msg)
        case 409: return .pcError(.busy, msg)
        case 400: return .pcError(.badFrame, msg)
        case 404, 415: return .pcError(.unsupported, msg)
        default: return .pcError(.internalError, msg)
        }
    }
}
