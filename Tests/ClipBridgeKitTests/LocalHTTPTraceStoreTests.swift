import Foundation
import Testing
@testable import ClipBridgeKit

struct LocalHTTPTraceStoreTests {
    func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("cb-trace-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test func disabledWritesNothing() {
        let s = TraceStore()
        s.configure(directory: tempDir(), enabled: false)
        #expect(s.begin() == nil)
        s.writeItems([], title: "x")
        #expect(s.files().isEmpty)
    }

    @Test func requestTraceHoldsExactBytesAndGetsItsName() throws {
        let s = TraceStore()
        s.configure(directory: tempDir(), enabled: true)
        let t = try #require(s.begin())
        let req = Data("POST /send HTTP/1.1\r\nContent-Type: application/x-www-form-urlencoded\r\n\r\nmode=full".utf8)
        t.request(req.prefix(20)); t.request(req.dropFirst(20))  // arrives in pieces
        t.response(Data("HTTP/1.1 200 OK\r\n\r\n{\"status\":\"sent\"}".utf8))
        t.finish(method: "POST", path: "/send", status: 200)
        let f = try #require(s.files().first)
        #expect(f.lastPathComponent.hasPrefix("00001 ") && f.lastPathComponent.hasSuffix(" POST send 200.txt"))
        let text = try Data(contentsOf: f)
        #expect(text.range(of: req) != nil)  // byte for byte, CRLFs included
        #expect(String(decoding: text, as: UTF8.self).contains("===== response: exact bytes sent =====\nHTTP/1.1 200 OK"))
    }

    @Test func debugReadsAreNotKept() throws {
        let s = TraceStore()
        s.configure(directory: tempDir(), enabled: true)
        let t = try #require(s.begin())
        t.request(Data("GET /debug/files HTTP/1.1\r\n\r\n".utf8))
        t.finish(method: "GET", path: "/debug/files", status: 200)
        #expect(s.files().isEmpty)
    }

    @Test func itemsFileHasEveryRepInFull() throws {
        let s = TraceStore()
        s.configure(directory: tempDir(), enabled: true)
        let html = String(repeating: "<b>x</b>", count: 5000)  // larger than any preview cap
        s.writeItems([ClipItem([ClipRepresentation(uti: UTI.html, data: Data(html.utf8)),
                                ClipRepresentation(uti: UTI.plainText, data: Data("x".utf8))])], title: "pasteboard read")
        let text = String(decoding: try Data(contentsOf: try #require(s.files().first)), as: UTF8.self)
        #expect(text.contains("----- item 0 public.html (40000 bytes) -----\n" + html + "\n"))
        #expect(text.contains("----- item 0 public.utf8-plain-text (1 bytes) -----\nx\n"))
    }

    @Test func sequenceContinuesAfterRestartAndClearDeletes() throws {
        let dir = tempDir()
        let a = TraceStore(); a.configure(directory: dir, enabled: true)
        a.writeItems([], title: "one")
        let b = TraceStore(); b.configure(directory: dir, enabled: true)
        b.writeItems([], title: "two")
        #expect(b.files().map { String($0.lastPathComponent.prefix(5)) } == ["00001", "00002"])
        b.clear()
        #expect(b.files().isEmpty)
    }
}
