import Foundation
import Testing
@testable import ClipBridgeKit

/// Fake Windows HTTP server behind `HTTPTransport`, built from the codec.
final class FakeHTTPServer: HTTPTransport, @unchecked Sendable {
    let token: String
    private let lock = NSLock()
    var mode: BridgeMode = .wireless
    var clipboard: [ClipItem] = []
    var received: [ClipItem]?
    var requests: [HTTPRequestSpec] = []
    var unreachable = false
    var expiredCaptures = false
    var override: HTTPResponseSpec?

    init(token: String) { self.token = token }

    func send(_ req: HTTPRequestSpec) async throws -> HTTPResponseSpec {
        try lock.withLock { () throws -> HTTPResponseSpec in
            requests.append(req)
            if unreachable { throw URLError(.cannotConnectToHost) }
            if let override { return override }
            return handle(req)
        }
    }

    private func json(_ status: Int, _ s: String) -> HTTPResponseSpec {
        HTTPResponseSpec(status: status, headers: ["Content-Type": "application/json"], body: Data(s.utf8))
    }

    private func handle(_ req: HTTPRequestSpec) -> HTTPResponseSpec {
        let path = req.url.path
        if path == "/healthz" { return json(200, #"{"ok":true,"protocol":2}"#) }
        guard req.headers["Authorization"] == "Bearer \(token)" else {
            return json(401, #"{"ok":false,"error":"unauthorized","message":"Bad token"}"#)
        }
        if path == "/status" {
            return HTTPResponseSpec(status: 200, body: StatusReply(mode: mode, pcName: "TEST-PC", paired: true).encoded())
        }
        guard mode == .wireless else { return json(503, #"{"ok":false,"error":"wrong_mode","message":"Wired mode"}"#) }
        let frames = ["Content-Type": WirelessClient.framesContentType]
        switch (req.method, path) {
        case ("POST", "/bundle"):
            guard case .data(let body) = req.body, req.headers["Content-Type"] == WirelessClient.framesContentType,
                  let fs = try? FrameDecoder.decodeAll(body),
                  (try? SessionValidator.validate(fs, context: .bundleBody)) != nil else {
                return json(400, #"{"ok":false,"error":"bad_request","message":"Bad body"}"#)
            }
            var a = BundleAssembler()
            for f in fs { _ = try? a.consume(f) }
            received = a.items
            return json(200, #"{"ok":true,"items":\#(a.items.count)}"#)
        case ("GET", "/bundle/manifest"):
            if clipboard.isEmpty { return HTTPResponseSpec(status: 204) }
            var h = frames
            h["x-clipbridge-capture"] = "cap 1/2"
            return HTTPResponseSpec(status: 200, headers: h,
                                    body: FrameCodec.encode(.manifest(BundleManifest(items: clipboard))))
        case ("GET", "/bundle"):
            if clipboard.isEmpty { return HTTPResponseSpec(status: 204) }
            if expiredCaptures && req.url.query != nil {
                return json(404, #"{"ok":false,"error":"not_found","message":"Capture expired"}"#)
            }
            return HTTPResponseSpec(status: 200, headers: frames, body: BundleEncoder.encode(clipboard))
        default:
            return json(404, #"{"ok":false,"error":"not_found","message":"No such endpoint"}"#)
        }
    }
}

@Suite struct WirelessClientTests {
    static let token = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    let pairing = PairingRecord(pcName: "TEST-PC", host: "192.0.2.10", port: 47433, token: WirelessClientTests.token)

    @Test func status() async throws {
        let server = FakeHTTPServer(token: Self.token)
        let c = WirelessClient(pairing: pairing, http: server)
        let s = try await c.status(timeout: .milliseconds(500))
        #expect(s.mode == .wireless)
        #expect(s.pcName == "TEST-PC")
        let req = try #require(server.requests.last)
        #expect(req.url.absoluteString == "http://192.0.2.10:47433/status")
        #expect(req.headers["Authorization"] == "Bearer \(Self.token)")
        #expect(req.timeout == .milliseconds(500))
    }

    @Test func statusErrors() async throws {
        let server = FakeHTTPServer(token: "other")
        let c = WirelessClient(pairing: pairing, http: server)
        await #expect(throws: BridgeError.auth) { _ = try await c.status() }
        server.unreachable = true
        await #expect(throws: BridgeError.noPC) { _ = try await c.status() }
        server.unreachable = false
        server.override = HTTPResponseSpec(status: 200, body: Data("not json".utf8))
        await #expect(throws: BridgeError.self) { _ = try await c.status() }
    }

    @Test func sendBundle() async throws {
        let server = FakeHTTPServer(token: Self.token)
        let c = WirelessClient(pairing: pairing, http: server)
        #expect(try await c.sendBundle(sampleItems) == 2)
        #expect(server.received == sampleItems)
        let req = try #require(server.requests.last)
        #expect(req.method == "POST")
        #expect(req.headers["Content-Type"] == "application/vnd.clipbridge.frames")
        #expect(req.headers["Expect"] == nil)
        // Large uploads ask for 100-continue so an early 413 is readable.
        let big = [ClipItem([ClipRepresentation(uti: UTI.data, name: "big.bin", data: Data(count: (1 << 20) + 1))])]
        #expect(try await c.sendBundle(big) == 1)
        #expect(server.requests.last?.headers["Expect"] == "100-continue")
        #expect(server.requests.last?.timeout == .seconds(6))
    }

    @Test func sendErrors() async throws {
        let server = FakeHTTPServer(token: Self.token)
        let c = WirelessClient(pairing: pairing, http: server)
        for (status, expected) in [(413, BridgeError.pcError(.tooLarge, "m")), (409, .pcError(.busy, "m")),
                                   (503, .noPC), (401, .auth), (500, .pcError(.internalError, "m"))] {
            server.override = HTTPResponseSpec(status: status,
                                               body: Data(#"{"ok":false,"error":"x","message":"m"}"#.utf8))
            await #expect(throws: expected) { try await c.sendBundle(sampleItems) }
        }
        server.override = nil
        server.mode = .wired
        await #expect(throws: BridgeError.noPC) { try await c.sendBundle(sampleItems) }
        server.mode = .wireless
        server.unreachable = true
        await #expect(throws: BridgeError.self) { try await c.sendBundle(sampleItems) }
        let tooMany = Array(repeating: ClipItem([ClipRepresentation(uti: UTI.plainText, data: Data())]), count: 65)
        server.unreachable = false
        await #expect(throws: BridgeError.self) { try await c.sendBundle(tooMany) }
    }

    @Test func fetchManifestAndBundle() async throws {
        let server = FakeHTTPServer(token: Self.token)
        server.clipboard = sampleItems
        let c = WirelessClient(pairing: pairing, http: server)
        let (m, capture) = try await c.fetchManifest()
        #expect(m == BundleManifest(items: sampleItems))
        #expect(m.needsForeground)
        #expect(capture == "cap 1/2")
        let items = try await c.fetchBundle(captureID: capture)
        #expect(items == sampleItems)
        #expect(server.requests.last?.url.query == "capture=cap%201%2F2")
    }

    @Test func expiredCaptureRetriesOnce() async throws {
        let server = FakeHTTPServer(token: Self.token)
        server.clipboard = sampleItems
        server.expiredCaptures = true
        let c = WirelessClient(pairing: pairing, http: server)
        #expect(try await c.fetchBundle(captureID: "old") == sampleItems)
        #expect(server.requests.count == 2)
        #expect(server.requests.last?.url.query == nil)
    }

    @Test func emptyClipboard() async throws {
        let server = FakeHTTPServer(token: Self.token)
        let c = WirelessClient(pairing: pairing, http: server)
        let (m, capture) = try await c.fetchManifest()
        #expect(m.isEmpty)
        #expect(capture == nil)
        #expect(try await c.fetchBundle().isEmpty)
    }

    @Test func badBodies() async throws {
        let server = FakeHTTPServer(token: Self.token)
        let c = WirelessClient(pairing: pairing, http: server)
        let full = BundleEncoder.encode(sampleItems)
        for body in [full.prefix(full.count - 10), full + FrameCodec.encode(.ack), Vectors.data("seq_index_gap").dropFirst(64),
                     Data("garbage".utf8)] {
            server.override = HTTPResponseSpec(status: 200, body: Data(body))
            await #expect(throws: BridgeError.self) { _ = try await c.fetchBundle() }
        }
        server.override = HTTPResponseSpec(status: 200, body: full)
        await #expect(throws: BridgeError.self) { _ = try await c.fetchManifest() }
    }

    @Test func bodyFromFile() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cb-\(UUID().uuidString).bin")
        try BundleEncoder.encode(sampleItems).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let server = FakeHTTPServer(token: Self.token)
        server.override = HTTPResponseSpec(status: 200, bodyFile: url)
        let c = WirelessClient(pairing: pairing, http: server)
        #expect(try await c.fetchBundle() == sampleItems)
    }

    @Test func ipv6Host() {
        let p = PairingRecord(pcName: "PC", host: "fe80::1", port: 47433, token: Self.token)
        #expect(WirelessClient(pairing: p, http: FakeHTTPServer(token: "")).baseURL.absoluteString == "http://[fe80::1]:47433")
    }
}
