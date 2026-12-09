import Foundation
import Testing
@testable import ClipBridgeKit

struct LocalHTTPDebugLogTests {
    @Test func offRecordsNothing() async {
        let log = DebugLog(enabled: false)
        await log.record(source: "request", title: "x", fields: [])
        #expect(await log.snapshot().isEmpty)
    }

    @Test func requestShowsHeadersAndFieldValues() async throws {
        let body = "mode=auto&text=Hello+%3Cb%3Ebold%3C%2Fb%3E"
        let raw = "POST /send HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/x-www-form-urlencoded\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n" + body
        var reader = ControlRequestReader()
        let req = try #require(try reader.feed(Data(raw.utf8)))
        let log = DebugLog(enabled: true)
        await log.record(request: req)
        let e = try #require(await log.snapshot().first)
        #expect(e.title == "POST /send")
        #expect(e.fields.contains { $0.name == "header Content-Type" && $0.preview == "application/x-www-form-urlencoded" })
        #expect(e.fields.contains { $0.name == "field 1 text" && $0.preview == "Hello <b>bold</b>" })
        #expect(e.fields.contains { $0.name == "raw body" && $0.preview == body })
    }

    @Test func itemsShowEveryRepresentation() async throws {
        let item = ClipItem([ClipRepresentation(uti: UTI.html, data: Data("<p>x</p>".utf8)),
                             ClipRepresentation(uti: UTI.png, data: Data([0x89, 0x50, 0x4E, 0x47, 0, 1]))])
        let log = DebugLog(enabled: true)
        await log.record(items: [item], source: "pasteboard read", title: "t")
        let f = try #require(await log.snapshot().first).fields
        #expect(f.map(\.name) == ["item 0 public.html", "item 0 public.png"])
        #expect(f[0].preview == "<p>x</p>")
        #expect(f[1].preview.hasPrefix("hex:\n89 50 4e 47 00 01"))
    }

    @Test func longTextIsCutWithACount() {
        let s = String(repeating: "a", count: DebugLog.maxTextBytes + 10)
        let p = DebugLog.preview(Data(s.utf8), total: UInt64(s.utf8.count))
        #expect(p.hasSuffix("... (10 more bytes)"))
    }

    @Test func ringKeepsLast100AndOffClears() async {
        let log = DebugLog(enabled: true)
        for i in 0..<120 { await log.record(source: "request", title: "\(i)", fields: []) }
        let s = await log.snapshot()
        #expect(s.count == DebugLog.maxEntries && s.first?.title == "20")
        await log.setEnabled(false)
        #expect(await log.snapshot().isEmpty)
    }

    @Test func endpointIsOffByDefaultAndServesJSONWhenOn() async throws {
        let log = DebugLog(enabled: false)
        let api = ControlAPI(router: StubRouter(), settings: { AppSettings() }, runLog: RunLog(), debug: log)
        let off = await api.handle(ControlRequest(method: "GET", path: "/debug/log"))
        #expect(String(decoding: off.bodyData, as: UTF8.self).contains("Debug log is off"))
        await log.setEnabled(true)
        _ = await api.handle(ControlRequest(method: "GET", path: "/healthz"))
        let on = await api.handle(ControlRequest(method: "GET", path: "/debug/log"))
        let entries = try JSONDecoder.iso.decode([DebugEntry].self, from: on.bodyData)
        #expect(entries.map(\.title) == ["GET /healthz"])  // the /debug call itself is not logged
    }
}

private extension JSONDecoder {
    static var iso: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
}

private extension HTTPResponse {
    var bodyData: Data { if case let .data(d) = body { return d } else { return Data() } }
}

private struct StubRouter: BridgeRouting {
    func send(_ items: [ClipItem]) async throws -> SendOutcome { throw RouterError.unreachable(.wired) }
    func receive(decide: @escaping @Sendable (BundleSummary) -> Bool) async throws -> ReceivedBundle {
        throw RouterError.unreachable(.wired)
    }
    func status() async -> BridgeStatusResult { BridgeStatusResult(reachable: false) }
}
