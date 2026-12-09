import Foundation

public enum MultipartError: Error, Sendable, Equatable {
    case missingBoundary
    case malformed(String)
    case tooLarge
    case io
}

public enum PartBody: Sendable, Equatable {
    case data(Data)
    /// Spilled to a temp file owned by the caller (delete it when done).
    case file(URL, size: UInt64)

    public var size: UInt64 {
        switch self {
        case let .data(d): return UInt64(d.count)
        case let .file(_, size): return size
        }
    }

    /// Loads the bytes; files are memory-mapped.
    public func load() throws -> Data {
        switch self {
        case let .data(d): return d
        case let .file(url, _): return try Data(contentsOf: url, options: .alwaysMapped)
        }
    }
}

public struct MultipartPart: Sendable, Equatable {
    public var name: String?
    public var filename: String?
    public var contentType: String?
    public var body: PartBody

    public init(name: String?, filename: String?, contentType: String?, body: PartBody) {
        self.name = name; self.filename = filename; self.contentType = contentType; self.body = body
    }
}

public struct MultipartParser {
    /// 16 MB keeps photos in memory (1 MB wrote every photo to flash and mapped it back).
    public static let defaultSpill = 16 * 1024 * 1024
    private enum State { case preamble, afterDelimiter, headers, body, done }

    private let delimiter: [UInt8]          // CRLF "--" boundary
    private let spillThreshold: Int
    private let maxTotal: UInt64
    private let tempDirectory: URL
    private var state: State = .preamble
    private var buffer: [UInt8] = [13, 10]  // lets the first boundary match like the others
    private var total: UInt64 = 0
    private var parts: [MultipartPart] = []
    private var current: PartSink?
    private var currentHeaders: (name: String?, filename: String?, contentType: String?) = (nil, nil, nil)

    public init(boundary: String, spillThreshold: Int = MultipartParser.defaultSpill, maxTotal: UInt64 = Limits.maxSession,
                tempDirectory: URL = FileManager.default.temporaryDirectory) throws {
        guard !boundary.isEmpty, boundary.utf8.count <= 200 else { throw MultipartError.missingBoundary }
        delimiter = [13, 10, 45, 45] + Array(boundary.utf8)
        self.spillThreshold = spillThreshold
        self.maxTotal = maxTotal
        self.tempDirectory = tempDirectory
    }

    public static func boundary(fromContentType contentType: String?) -> String? {
        guard let contentType else { return nil }
        let params = HeaderParams.parse(contentType)
        guard params.value.lowercased().hasPrefix("multipart/") else { return nil }
        guard let b = params.params["boundary"], !b.isEmpty else { return nil }
        return b
    }

    public mutating func feed(_ data: Data) throws {
        buffer.append(contentsOf: data)
        do { try process(final: false) } catch { discard(); throw error }
    }

    /// Ends the body and returns the parts. Throws when the closing boundary is missing.
    public mutating func finish() throws -> [MultipartPart] {
        do { try process(final: true) } catch { discard(); throw error }
        guard case .done = state else {
            discard()
            throw MultipartError.malformed("Missing closing boundary")
        }
        return parts
    }

    public mutating func discard() {
        current?.cancel()
        current = nil
        for part in parts { if case let .file(url, _) = part.body { try? FileManager.default.removeItem(at: url) } }
        parts = []
    }

    private mutating func process(final: Bool) throws {
        while true {
            switch state {
            case .done:
                buffer.removeAll()
                return
            case .preamble:
                if let i = ByteSearch.find(delimiter, in: buffer) {
                    buffer.removeFirst(i + delimiter.count)
                    state = .afterDelimiter
                } else {
                    let keep = delimiter.count - 1
                    if buffer.count > keep { buffer.removeFirst(buffer.count - keep) }
                    return
                }
            case .afterDelimiter:
                // "--" (close), or optional whitespace then CRLF
                if buffer.count >= 2 && buffer[0] == 45 && buffer[1] == 45 {
                    state = .done
                    continue
                }
                var i = 0
                while i < buffer.count && (buffer[i] == 32 || buffer[i] == 9) { i += 1 }
                if buffer.count < i + 2 {
                    if final { throw MultipartError.malformed("Truncated boundary") }
                    return
                }
                guard buffer[i] == 13 && buffer[i + 1] == 10 else { throw MultipartError.malformed("Bad boundary line") }
                buffer.removeFirst(i + 2)
                state = .headers
            case .headers:
                if buffer.count >= 2 && buffer[0] == 13 && buffer[1] == 10 {
                    buffer.removeFirst(2)
                    try beginPart(headerLines: [])
                    continue
                }
                guard let end = ByteSearch.find([13, 10, 13, 10], in: buffer) else {
                    if buffer.count > 16 * 1024 { throw MultipartError.malformed("Part headers too large") }
                    if final { throw MultipartError.malformed("Truncated part headers") }
                    return
                }
                let text = MultipartParser.decodeHeaderText(Array(buffer[0..<end]))
                buffer.removeFirst(end + 4)
                try beginPart(headerLines: text.components(separatedBy: "\r\n"))
            case .body:
                var searchFrom = 0
                var matched: Int?
                var needMore = false
                while let i = ByteSearch.find(delimiter, in: buffer, from: searchFrom) {
                    let after = i + delimiter.count
                    if buffer.count < after + 2 { needMore = true; matched = nil; searchFrom = i; break }
                    let a = buffer[after], b = buffer[after + 1]
                    if (a == 45 && b == 45) || (a == 13 && b == 10) || a == 32 || a == 9 {
                        matched = i
                        break
                    }
                    // boundary-like run inside the payload
                    searchFrom = i + 1
                }
                if let i = matched {
                    try write(buffer[0..<i])
                    buffer.removeFirst(i + delimiter.count)
                    try endPart()
                    state = .afterDelimiter
                    continue
                }
                if final { throw MultipartError.malformed("Truncated part") }
                // keep anything that could still be the start of a delimiter
                let safe = needMore ? searchFrom : max(0, buffer.count - (delimiter.count + 1))
                if safe > 0 {
                    try write(buffer[0..<safe])
                    buffer.removeFirst(safe)
                }
                return
            }
        }
    }

    private mutating func beginPart(headerLines: [String]) throws {
        var name: String?, filename: String?, filenameStar: String?, contentType: String?
        for line in headerLines where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "content-disposition" {
                let p = HeaderParams.parse(value)
                name = p.params["name"]
                filename = p.params["filename"]
                filenameStar = p.params["filename*"].flatMap(HeaderParams.decodeExtended)
            } else if key == "content-type" {
                contentType = value.isEmpty ? nil : value
            }
        }
        let finalName = (filenameStar ?? filename).map(MultipartParser.sanitizeFilename)
        currentHeaders = (name, (finalName?.isEmpty ?? true) ? nil : finalName, contentType)
        current = PartSink(spillThreshold: spillThreshold, directory: tempDirectory)
        state = .body
    }

    private mutating func write(_ bytes: ArraySlice<UInt8>) throws {
        guard !bytes.isEmpty else { return }
        total += UInt64(bytes.count)
        if total > maxTotal { discard(); throw MultipartError.tooLarge }
        do { try current?.append(bytes) } catch { discard(); throw MultipartError.io }
    }

    private mutating func endPart() throws {
        guard let sink = current else { return }
        current = nil
        let body: PartBody
        do { body = try sink.close() } catch { discard(); throw MultipartError.io }
        parts.append(MultipartPart(name: currentHeaders.name, filename: currentHeaders.filename,
                                   contentType: currentHeaders.contentType, body: body))
    }

    static func decodeHeaderText(_ bytes: [UInt8]) -> String {
        if let s = String(bytes: bytes, encoding: .utf8) { return s }
        return String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    static func sanitizeFilename(_ raw: String) -> String {
        let last = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        let cleaned = String(last.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F }.map(Character.init))
        var result = cleaned
        while result.utf8.count > Limits.maxName { result.removeLast() }
        return result
    }
}

final class PartSink {
    private let spillThreshold: Int
    private let directory: URL
    private var memory = Data()
    private var handle: FileHandle?
    private var url: URL?
    private var size: UInt64 = 0

    init(spillThreshold: Int, directory: URL) {
        self.spillThreshold = spillThreshold
        self.directory = directory
    }

    func append(_ bytes: ArraySlice<UInt8>) throws {
        size += UInt64(bytes.count)
        if let handle {
            try handle.write(contentsOf: bytes)
            return
        }
        memory.append(contentsOf: bytes)
        if memory.count > spillThreshold {
            let fileURL = directory.appendingPathComponent("cb-part-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else { throw MultipartError.io }
            let h = try FileHandle(forWritingTo: fileURL)
            url = fileURL
            handle = h
            try h.write(contentsOf: memory)
            memory = Data()
        }
    }

    func close() throws -> PartBody {
        if let handle, let url {
            try handle.close()
            self.handle = nil
            return .file(url, size: size)
        }
        return .data(memory)
    }

    func cancel() {
        try? handle?.close()
        handle = nil
        if let url { try? FileManager.default.removeItem(at: url) }
    }
}

enum HeaderParams {
    static func parse(_ header: String) -> (value: String, params: [String: String]) {
        let scalars = Array(header.unicodeScalars)
        var i = 0
        func skipSpace() { while i < scalars.count && (scalars[i] == " " || scalars[i] == "\t") { i += 1 } }
        var value = ""
        while i < scalars.count && scalars[i] != ";" { value.unicodeScalars.append(scalars[i]); i += 1 }
        var params: [String: String] = [:]
        while i < scalars.count {
            i += 1 // ';'
            skipSpace()
            var key = ""
            while i < scalars.count && scalars[i] != "=" && scalars[i] != ";" { key.unicodeScalars.append(scalars[i]); i += 1 }
            key = key.trimmingCharacters(in: .whitespaces).lowercased()
            var val = ""
            if i < scalars.count && scalars[i] == "=" {
                i += 1
                skipSpace()
                if i < scalars.count && scalars[i] == "\"" {
                    i += 1
                    while i < scalars.count && scalars[i] != "\"" {
                        if scalars[i] == "\\" && i + 1 < scalars.count { i += 1 }
                        val.unicodeScalars.append(scalars[i])
                        i += 1
                    }
                    if i < scalars.count { i += 1 }
                    while i < scalars.count && scalars[i] != ";" { i += 1 }
                } else {
                    while i < scalars.count && scalars[i] != ";" { val.unicodeScalars.append(scalars[i]); i += 1 }
                    val = val.trimmingCharacters(in: .whitespaces)
                }
            }
            if !key.isEmpty && params[key] == nil { params[key] = val }
        }
        return (value.trimmingCharacters(in: .whitespaces), params)
    }

    /// RFC 5987 `charset'lang'percent-encoded`.
    static func decodeExtended(_ raw: String) -> String? {
        let pieces = raw.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
        guard pieces.count == 3 else { return nil }
        let charset = pieces[0].lowercased()
        var bytes: [UInt8] = []
        var it = Array(pieces[2].utf8)[...]
        while let c = it.popFirst() {
            if c == 37, it.count >= 2, let v = UInt8(String(decoding: it.prefix(2), as: UTF8.self), radix: 16) {
                bytes.append(v)
                it = it.dropFirst(2)
            } else {
                bytes.append(c)
            }
        }
        switch charset {
        case "utf-8": return String(bytes: bytes, encoding: .utf8)
        case "iso-8859-1": return String(bytes: bytes, encoding: .isoLatin1)
        default: return String(bytes: bytes, encoding: .utf8)
        }
    }
}
