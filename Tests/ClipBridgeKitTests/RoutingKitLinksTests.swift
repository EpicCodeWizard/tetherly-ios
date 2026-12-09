import Foundation
import Testing
@testable import ClipBridgeKit

/// Fake HTTPTransport keyed by method + path.
final class RoutingFakeHTTP: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [String: @Sendable (HTTPRequestSpec) throws -> HTTPResponseSpec] = [:]
    private var _log: [String] = []
    var log: [String] { lock.withLock { _log } }

    func on(_ key: String, _ h: @escaping @Sendable (HTTPRequestSpec) throws -> HTTPResponseSpec) {
        lock.withLock { handlers[key] = h }
    }

    func send(_ req: HTTPRequestSpec) async throws -> HTTPResponseSpec {
        let full = req.method + " " + req.url.path + (req.url.query.map { "?" + $0 } ?? "")
        let h: (@Sendable (HTTPRequestSpec) throws -> HTTPResponseSpec)? = lock.withLock {
            _log.append(full)
            return handlers[full] ?? handlers[req.method + " " + req.url.path]
        }
        guard let h else { throw URLError(.cannotConnectToHost) }
        return try h(req)
    }
}

struct RoutingFailingAcceptor: WiredAcceptor {
    func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream { throw BridgeError.noPC }
}

@Suite struct RoutingKitLinksTests {
    static let token = String(repeating: "A", count: 43)
    static let pairing = PairingRecord(pcName: "DESKTOP-1", host: "192.168.1.5", port: 47433, token: token)

    static func statusJSON(_ mode: String) -> Data {
        Data("{\"mode\":\"\(mode)\",\"pcName\":\"DESKTOP-1\",\"protocol\":2,\"capabilities\":[\"send\",\"receive\"],\"formats\":true,\"paired\":true}".utf8)
    }

    @Test func wirelessUnpairedIsUnreachable() async throws {
        let http = RoutingFakeHTTP()
        let link = WirelessLink(http: http, pairing: { nil })
        #expect(try await link.probe(intent: .send, timeout: .milliseconds(500)) == nil)
        #expect(http.log.isEmpty)
    }

    @Test func wirelessProbeRequiresWirelessMode() async throws {
        let http = RoutingFakeHTTP()
        http.on("GET /status") { _ in HTTPResponseSpec(status: 200, body: RoutingKitLinksTests.statusJSON("wired")) }
        let link = WirelessLink(http: http, pairing: { RoutingKitLinksTests.pairing })
        #expect(try await link.probe(intent: .status, timeout: .milliseconds(500)) == nil)
    }

    @Test func wirelessProbeTimeoutIsPassedAndAuthIsDefinite() async throws {
        let http = RoutingFakeHTTP()
        let seen = KitErrors.Box<Duration?>(nil)
        http.on("GET /status") { req in
            seen.set(req.timeout)
            return HTTPResponseSpec(status: 401, body: Data("{\"ok\":false,\"error\":\"unauthorized\"}".utf8))
        }
        let link = WirelessLink(http: http, pairing: { RoutingKitLinksTests.pairing })
        await #expect(throws: RouterError.self) { _ = try await link.probe(intent: .send, timeout: .milliseconds(500)) }
        #expect(seen.get() == .milliseconds(500))
    }

    @Test func wirelessUnreachableAndWrongModeServer() async throws {
        let http = RoutingFakeHTTP()
        let link = WirelessLink(http: http, pairing: { RoutingKitLinksTests.pairing })
        #expect(try await link.probe(intent: .send, timeout: .milliseconds(500)) == nil)
        http.on("GET /status") { _ in HTTPResponseSpec(status: 503) }
        #expect(try await link.probe(intent: .send, timeout: .milliseconds(500)) == nil)
    }

    @Test func wirelessSendAndStatusThroughRouter() async throws {
        let http = RoutingFakeHTTP()
        http.on("GET /status") { _ in HTTPResponseSpec(status: 200, body: RoutingKitLinksTests.statusJSON("wireless")) }
        let got = KitErrors.Box<Data?>(nil)
        http.on("POST /bundle") { req in
            if case let .data(d) = req.body { got.set(d) }
            #expect(req.headers["Authorization"] == "Bearer \(RoutingKitLinksTests.token)")
            return HTTPResponseSpec(status: 200, body: Data("{\"ok\":true,\"items\":1}".utf8))
        }
        let router = BridgeRouter(wired: WiredLink(acceptor: RoutingFailingAcceptor(), pairing: { nil }),
                                  wireless: WirelessLink(http: http, pairing: { RoutingKitLinksTests.pairing }),
                                  cache: MemoryModeCache(.wireless))
        let out = try await router.send([text("hi")])
        #expect(out.mode == .wireless)
        #expect(out.bytes == 2)
        #expect(got.get() == BundleEncoder.encode([text("hi")]))
        let st = await router.status()
        #expect(st.reachable)
        #expect(st.mode == .wireless)
        #expect(st.pcName == "DESKTOP-1")
        #expect(st.capabilities == ["send", "receive"])
    }

    @Test func wirelessReceiveUsesCaptureAndRetriesWhenExpired() async throws {
        let items = [text("from pc")]
        let manifestBody = FrameCodec.encode([Frame.manifest(BundleManifest(items: items))])
        let http = RoutingFakeHTTP()
        http.on("GET /status") { _ in HTTPResponseSpec(status: 200, body: RoutingKitLinksTests.statusJSON("wireless")) }
        http.on("GET /bundle/manifest") { _ in
            HTTPResponseSpec(status: 200, headers: ["X-ClipBridge-Capture": "c1"], body: manifestBody)
        }
        http.on("GET /bundle?capture=c1") { _ in HTTPResponseSpec(status: 404) }
        http.on("GET /bundle") { _ in HTTPResponseSpec(status: 200, body: BundleEncoder.encode(items)) }
        let link = WirelessLink(http: http, pairing: { RoutingKitLinksTests.pairing })
        let ch = try #require(try await link.probe(intent: .receive, timeout: .milliseconds(500)))
        let (summary, got, declined) = try await ch.receive(decide: { _ in true })
        #expect(!declined)
        #expect(got == items)
        #expect(summary.itemCount == 1)
        #expect(http.log.suffix(2) == ["GET /bundle?capture=c1", "GET /bundle"])
    }

    @Test func wirelessReceiveEmptyAndDeclined() async throws {
        let http = RoutingFakeHTTP()
        http.on("GET /status") { _ in HTTPResponseSpec(status: 200, body: RoutingKitLinksTests.statusJSON("wireless")) }
        http.on("GET /bundle/manifest") { _ in HTTPResponseSpec(status: 204) }
        let link = WirelessLink(http: http, pairing: { RoutingKitLinksTests.pairing })
        let ch = try #require(try await link.probe(intent: .receive, timeout: .milliseconds(500)))
        let (_, got, _) = try await ch.receive(decide: { _ in true })
        #expect(got.isEmpty)

        let items = [ClipItem([ClipRepresentation(uti: UTI.html, data: Data([1])), ClipRepresentation(uti: UTI.rtf, data: Data([2]))])]
        let body = FrameCodec.encode([Frame.manifest(BundleManifest(items: items))])
        http.on("GET /bundle/manifest") { _ in HTTPResponseSpec(status: 200, body: body) }
        let (s, none, declined) = try await ch.receive(decide: { !$0.needsForeground })
        #expect(s.needsForeground)
        #expect(declined)
        #expect(none.isEmpty)
        #expect(!http.log.contains("GET /bundle"))
    }

    @Test func wirelessTransferErrorsMapToCodes() async throws {
        let http = RoutingFakeHTTP()
        http.on("GET /status") { _ in HTTPResponseSpec(status: 200, body: RoutingKitLinksTests.statusJSON("wireless")) }
        http.on("POST /bundle") { _ in HTTPResponseSpec(status: 413, body: Data("{\"ok\":false,\"error\":\"too_large\"}".utf8)) }
        let router = BridgeRouter(wired: WiredLink(acceptor: RoutingFailingAcceptor(), pairing: { nil }),
                                  wireless: WirelessLink(http: http, pairing: { RoutingKitLinksTests.pairing }),
                                  cache: MemoryModeCache(.wireless))
        do {
            _ = try await router.send([text("x")])
            Issue.record("expected an error")
        } catch let e as RouterError {
            #expect(e.code == .tooLarge)
        }
        http.on("POST /bundle") { _ in HTTPResponseSpec(status: 409) }
        do {
            _ = try await router.send([text("x")])
            Issue.record("expected an error")
        } catch let e as RouterError {
            #expect(e.code == .busy)
        }
    }

    @Test func wiredAcceptFailureIsUnreachable() async throws {
        let link = WiredLink(acceptor: RoutingFailingAcceptor(), pairing: { nil })
        #expect(try await link.probe(intent: .send, timeout: .milliseconds(500)) == nil)
    }
}
