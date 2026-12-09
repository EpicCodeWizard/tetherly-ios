import Foundation
import Testing
@testable import ClipBridgeKit

@Suite struct LocalHTTPParserTests {
    func parse(_ raw: String, chunkSize: Int = .max) throws -> (HTTPRequestHead?, Data, Bool) {
        try parse(Data(raw.utf8), chunkSize: chunkSize)
    }

    func parse(_ raw: Data, chunkSize: Int = .max) throws -> (HTTPRequestHead?, Data, Bool) {
        var p = HTTPRequestParser()
        var head: HTTPRequestHead?
        var body = Data()
        var ended = false
        var i = raw.startIndex
        while i < raw.endIndex {
            let j = raw.index(i, offsetBy: min(chunkSize, raw.endIndex - i))
            for e in try p.feed(raw[i..<j]) {
                switch e {
                case let .head(h): head = h
                case let .body(d): body.append(d)
                case .end: ended = true
                }
            }
            i = j
        }
        return (head, body, ended)
    }

    @Test func getWithQuery() throws {
        let (h, body, ended) = try parse("GET /status?wait=5&since=12&x=a%20b+c HTTP/1.1\r\nHost: 127.0.0.1:47432\r\nAccept: */*\r\n\r\n")
        #expect(ended)
        #expect(body.isEmpty)
        #expect(h?.method == "GET")
        #expect(h?.path == "/status")
        #expect(h?.query == ["wait": "5", "since": "12", "x": "a b c"])
        #expect(h?.header("host") == "127.0.0.1:47432")
    }

    @Test func contentLengthBodyByteByByte() throws {
        let (h, body, ended) = try parse("POST /send HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello", chunkSize: 1)
        #expect(h?.path == "/send")
        #expect(body == Data("hello".utf8))
        #expect(ended)
    }

    @Test func incompleteBodyIsTruncated() throws {
        var p = HTTPRequestParser()
        _ = try p.feed(Data("POST /send HTTP/1.1\r\nContent-Length: 10\r\n\r\nabc".utf8))
        #expect(throws: HTTPParseError.truncated) { try p.finish() }
    }

    @Test func chunkedBody() throws {
        let raw = "POST /send HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=1\r\nhello\r\n6\r\n world\r\n0\r\nX-Trailer: 1\r\n\r\n"
        for size in [1, 3, 7, Int.max] {
            let (_, body, ended) = try parse(raw, chunkSize: size)
            #expect(body == Data("hello world".utf8))
            #expect(ended)
        }
    }

    @Test func chunkedBinaryWithCRLFInside() throws {
        var raw = Data("POST /send HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n4\r\n".utf8)
        raw.append(contentsOf: [13, 10, 0, 255])
        raw.append(Data("\r\n0\r\n\r\n".utf8))
        let (_, body, ended) = try parse(raw, chunkSize: 2)
        #expect(body == Data([13, 10, 0, 255]))
        #expect(ended)
    }

    @Test func badChunkSize() {
        #expect(throws: HTTPParseError.badRequest("Bad chunk size")) {
            try parse("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n")
        }
    }

    @Test func unsupportedTransferEncoding() {
        #expect(throws: HTTPParseError.unsupportedTransferEncoding) {
            try parse("POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n")
        }
    }

    @Test func badRequestLine() {
        #expect(throws: HTTPParseError.badRequest("Bad request line")) { try parse("HELLO\r\n\r\n") }
        #expect(throws: HTTPParseError.badRequest("Bad request line")) { try parse("GET / SPDY/3\r\n\r\n") }
    }

    @Test func headTooLarge() {
        let big = "GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 20_000)
        #expect(throws: HTTPParseError.headTooLarge) { try parse(big) }
    }

    @Test func bodyLimit() {
        var p = HTTPRequestParser(maxBodyBytes: 4)
        #expect(throws: HTTPParseError.bodyTooLarge) {
            _ = try p.feed(Data("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\n".utf8))
        }
        var q = HTTPRequestParser(maxBodyBytes: 4)
        #expect(throws: HTTPParseError.bodyTooLarge) {
            _ = try q.feed(Data("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n".utf8))
        }
    }

    @Test func bytesAfterRequestAreIgnored() throws {
        var p = HTTPRequestParser()
        let events = try p.feed(Data("GET /healthz HTTP/1.1\r\n\r\nGET /other HTTP/1.1\r\n\r\n".utf8))
        #expect(events.count == 2)
        #expect(p.isComplete)
        #expect(try p.feed(Data("more".utf8)).isEmpty)
    }

    @Test func foldedHeader() throws {
        let (h, _, _) = try parse("GET / HTTP/1.1\r\nX-A: one\r\n  two\r\n\r\n")
        #expect(h?.header("X-A") == "one two")
    }

    @Test func responseSerialization() {
        let r = HTTPResponse.json(.object([("status", .string("ok")), ("protocol", .int(2))]))
        let text = String(decoding: r.serialized(), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("Content-Type: application/json; charset=utf-8\r\n"))
        #expect(text.contains("Content-Length: 28\r\n"))
        #expect(text.contains("Connection: close\r\n"))
        #expect(text.hasSuffix("\r\n\r\n{\"status\":\"ok\",\"protocol\":2}"))
    }

    @Test func responseDropsCallerLengthAndConnectionHeaders() {
        let r = HTTPResponse(status: 404, headers: [("Content-Length", "99"), ("connection", "keep-alive")], body: .data(Data("x".utf8)))
        let text = String(decoding: r.serializedHead(), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 404 Not Found\r\n"))
        #expect(!text.contains("99"))
        #expect(!text.contains("keep-alive"))
        #expect(text.contains("Content-Length: 1\r\n"))
    }

    @Test func jsonEscaping() {
        let v = JSONValue.object([("m", .string("a\"b\\c\n\u{1}é")), ("n", .null), ("b", .bool(false)), ("a", .array([.int(-1)]))])
        #expect(v.serialized() == "{\"m\":\"a\\\"b\\\\c\\n\\u0001é\",\"n\":null,\"b\":false,\"a\":[-1]}")
        let parsed = try? JSONSerialization.jsonObject(with: v.encoded()) as? [String: Any]
        #expect(parsed?["m"] as? String == "a\"b\\c\n\u{1}é")
    }
}
