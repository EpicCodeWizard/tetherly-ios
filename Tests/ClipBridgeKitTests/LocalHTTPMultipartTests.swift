import Foundation
import Testing
@testable import ClipBridgeKit

@Suite struct LocalHTTPMultipartTests {
    static let boundary = "----WebKitFormBoundaryAbC123"

    struct Part {
        var headers: [String]
        var body: Data
    }

    static func body(_ parts: [Part], boundary: String = boundary, preamble: String = "", epilogue: String = "") -> Data {
        var d = Data(preamble.utf8)
        for p in parts {
            d.append(Data("--\(boundary)\r\n".utf8))
            for h in p.headers { d.append(Data((h + "\r\n").utf8)) }
            d.append(Data("\r\n".utf8))
            d.append(p.body)
            d.append(Data("\r\n".utf8))
        }
        d.append(Data("--\(boundary)--\r\n\(epilogue)".utf8))
        return d
    }

    func tempDir() throws -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("cb-mp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    func parse(_ data: Data, chunk: Int = .max, spill: Int = 1024 * 1024, dir: URL? = nil,
               boundary: String = boundary) throws -> [MultipartPart] {
        var p = try MultipartParser(boundary: boundary, spillThreshold: spill,
                                    tempDirectory: dir ?? FileManager.default.temporaryDirectory)
        var i = data.startIndex
        while i < data.endIndex {
            let j = data.index(i, offsetBy: min(chunk, data.endIndex - i))
            try p.feed(data[i..<j])
            i = j
        }
        return try p.finish()
    }

    @Test func boundaryFromContentType() {
        #expect(MultipartParser.boundary(fromContentType: "multipart/form-data; boundary=abc") == "abc")
        #expect(MultipartParser.boundary(fromContentType: "multipart/form-data; charset=utf-8; boundary=\"a b;c\"") == "a b;c")
        #expect(MultipartParser.boundary(fromContentType: "Multipart/Form-Data;BOUNDARY=X") == "X")
        #expect(MultipartParser.boundary(fromContentType: "application/json") == nil)
        #expect(MultipartParser.boundary(fromContentType: "multipart/form-data") == nil)
        #expect(MultipartParser.boundary(fromContentType: nil) == nil)
    }

    @Test func textAndRepeatedFileFields() throws {
        let data = Self.body([
            Part(headers: ["Content-Disposition: form-data; name=\"text\""], body: Data("hello".utf8)),
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"a.png\"", "Content-Type: image/png"],
                 body: Data([0x89, 0x50, 0x4E, 0x47])),
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"b.pdf\"", "Content-Type: application/pdf"],
                 body: Data("%PDF".utf8)),
        ], preamble: "ignored preamble\r\n", epilogue: "trailing junk")
        for chunk in [1, 2, 5, 64, Int.max] {
            let parts = try parse(data, chunk: chunk)
            #expect(parts.count == 3)
            #expect(parts[0].name == "text")
            #expect(parts[0].filename == nil)
            #expect(parts[0].body == .data(Data("hello".utf8)))
            #expect(parts.filter { $0.name == "file" }.map(\.filename) == ["a.png", "b.pdf"])
            #expect(parts[1].contentType == "image/png")
            #expect(parts[1].body == .data(Data([0x89, 0x50, 0x4E, 0x47])))
        }
    }

    @Test func nonASCIIFilenameRawUTF8() throws {
        let data = Self.body([
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"Résumé 日本.txt\""], body: Data("x".utf8)),
        ])
        let parts = try parse(data)
        #expect(parts[0].filename == "Résumé 日本.txt")
        #expect(parts[0].contentType == nil)
    }

    @Test func filenameStarWinsAndPathIsStripped() throws {
        let data = Self.body([
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"fallback.txt\"; filename*=UTF-8''%E2%82%AC%20rates.txt"],
                 body: Data("1".utf8)),
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"C:\\\\dir\\\\evil.txt\""], body: Data("2".utf8)),
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"../../etc/passwd\""], body: Data("3".utf8)),
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"q\\\"uote.txt\""], body: Data("4".utf8)),
        ])
        let parts = try parse(data)
        #expect(parts.map(\.filename) == ["€ rates.txt", "evil.txt", "passwd", "q\"uote.txt"])
    }

    @Test func missingContentTypeAndEmptyHeaders() throws {
        var raw = Data("--\(Self.boundary)\r\n\r\nno headers\r\n".utf8)
        raw.append(Data("--\(Self.boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"x\"\r\n\r\n\r\n".utf8))
        raw.append(Data("--\(Self.boundary)--".utf8))
        let parts = try parse(raw)
        #expect(parts.count == 2)
        #expect(parts[0].name == nil)
        #expect(parts[0].body == .data(Data("no headers".utf8)))
        #expect(parts[1].contentType == nil)
        #expect(parts[1].body == .data(Data()))
    }

    @Test func binaryPayloadContainingBoundaryPrefix() throws {
        var payload = Data([0, 13, 10, 45, 45])                         // CRLF "--"
        payload.append(Data("----WebKitFormBoundaryAbC12".utf8))        // boundary minus its last char
        payload.append(Data([13, 10]))
        payload.append(Data("\r\n------WebKitFormBoundaryAbC123X".utf8)) // full boundary followed by a non-delimiter byte
        payload.append(Data((0..<300).map { UInt8($0 % 256) }))
        payload.append(Data([13, 10, 13]))
        let data = Self.body([
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"bin\"", "Content-Type: application/octet-stream"],
                 body: payload),
        ])
        for chunk in [1, 3, 17, 4096] {
            let parts = try parse(data, chunk: chunk)
            #expect(parts.count == 1)
            #expect(try parts[0].body.load() == payload)
        }
    }

    @Test func largePartSpillsToTempFile() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let big = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let data = Self.body([
            Part(headers: ["Content-Disposition: form-data; name=\"text\""], body: Data("small".utf8)),
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"big.bin\""], body: big),
        ])
        let parts = try parse(data, chunk: 8192, spill: 64 * 1024, dir: dir)
        #expect(parts[0].body == .data(Data("small".utf8)))
        guard case let .file(url, size) = parts[1].body else {
            Issue.record("expected a spilled file")
            return
        }
        #expect(size == UInt64(big.count))
        #expect(url.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path)
        #expect(try Data(contentsOf: url) == big)
    }

    @Test func tooLargeDeletesTempFiles() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = Self.body([
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"a\""], body: Data(count: 5000)),
            Part(headers: ["Content-Disposition: form-data; name=\"file\"; filename=\"b\""], body: Data(count: 5000)),
        ])
        var p = try MultipartParser(boundary: Self.boundary, spillThreshold: 100, maxTotal: 8000, tempDirectory: dir)
        #expect(throws: MultipartError.tooLarge) { try p.feed(data) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func missingClosingBoundary() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        var raw = Data("--\(Self.boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"a\"\r\n\r\n".utf8)
        raw.append(Data(count: 3000))
        var p = try MultipartParser(boundary: Self.boundary, spillThreshold: 100, tempDirectory: dir)
        try p.feed(raw)
        #expect(throws: MultipartError.malformed("Truncated part")) { _ = try p.finish() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    @Test func boundaryLineWithTrailingWhitespace() throws {
        var raw = Data("--\(Self.boundary)  \r\nContent-Disposition: form-data; name=\"text\"\r\n\r\nhi\r\n".utf8)
        raw.append(Data("--\(Self.boundary)--".utf8))
        let parts = try parse(raw)
        #expect(parts.first?.body == .data(Data("hi".utf8)))
    }

    @Test func extendedValueDecoding() {
        #expect(HeaderParams.decodeExtended("UTF-8''%E6%97%A5.txt") == "日.txt")
        #expect(HeaderParams.decodeExtended("iso-8859-1'en'%E9t%E9") == "été")
        #expect(HeaderParams.decodeExtended("nope") == nil)
    }

    @Test func readerStreamsAWholeSendRequest() throws {
        let body = Self.body([
            Part(headers: ["Content-Disposition: form-data; name=\"text\""], body: Data("hey".utf8)),
            Part(headers: ["Content-Disposition: form-data; name=\"mode\""], body: Data("auto".utf8)),
        ])
        var raw = Data("POST /send HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=\(Self.boundary)\r\nContent-Length: \(body.count)\r\n\r\n".utf8)
        raw.append(body)
        var reader = ControlRequestReader()
        var got: ControlRequest?
        for b in raw { if let r = try reader.feed(Data([b])) { got = r } }
        #expect(got?.method == "POST")
        #expect(got?.path == "/send")
        #expect(got?.parts.count == 2)
        #expect(got?.parts.last?.name == "mode")
    }

    @Test func readerChunkedMultipart() throws {
        let body = Self.body([Part(headers: ["Content-Disposition: form-data; name=\"text\""], body: Data("chunky".utf8))])
        var raw = Data("POST /send HTTP/1.1\r\nContent-Type: multipart/form-data; boundary=\(Self.boundary)\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let half = body.count / 2
        raw.append(Data(String(half, radix: 16).utf8)); raw.append(Data("\r\n".utf8))
        raw.append(body.prefix(half)); raw.append(Data("\r\n".utf8))
        raw.append(Data(String(body.count - half, radix: 16).utf8)); raw.append(Data("\r\n".utf8))
        raw.append(body.suffix(from: half)); raw.append(Data("\r\n0\r\n\r\n".utf8))
        var reader = ControlRequestReader()
        let got = try reader.feed(raw)
        #expect(got?.parts.first?.body == .data(Data("chunky".utf8)))
    }

    @Test func readerRejectsLargePlainBodyAndTruncation() throws {
        var reader = ControlRequestReader()
        let big = Data(count: ControlRequestReader.maxPlainBody + 1)
        var raw = Data("POST /receive HTTP/1.1\r\nContent-Length: \(big.count)\r\n\r\n".utf8)
        raw.append(big)
        #expect(throws: HTTPParseError.bodyTooLarge) { _ = try reader.feed(raw) }
        var r2 = ControlRequestReader()
        #expect(try r2.feed(Data("GET /healthz HTTP/1.1\r\n".utf8)) == nil)
        #expect(throws: HTTPParseError.truncated) { _ = try r2.finish() }
    }
}
