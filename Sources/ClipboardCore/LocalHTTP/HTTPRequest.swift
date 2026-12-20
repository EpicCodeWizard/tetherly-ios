import Foundation

public enum HTTPParseError: Error, Sendable, Equatable {
    case badRequest(String)
    case headTooLarge
    case bodyTooLarge
    case unsupportedTransferEncoding
    case truncated
}

public struct HTTPRequestHead: Sendable, Equatable {
    public var method: String
    public var target: String
    public var version: String
    /// Headers in arrival order; names keep their original case.
    public var headers: [(String, String)]

    public init(method: String, target: String, version: String = "HTTP/1.1", headers: [(String, String)] = []) {
        self.method = method; self.target = target; self.version = version; self.headers = headers
    }

    public static func == (a: HTTPRequestHead, b: HTTPRequestHead) -> Bool {
        a.method == b.method && a.target == b.target && a.version == b.version
            && a.headers.count == b.headers.count
            && zip(a.headers, b.headers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public func header(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.0.lowercased() == lower }?.1
    }

    public var path: String {
        let raw = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        return raw.removingPercentEncoding ?? raw
    }

    /// Query parameters; the first occurrence of a key wins.
    public var query: [String: String] {
        guard let q = target.firstIndex(of: "?") else { return [:] }
        var result: [String: String] = [:]
        for pair in target[target.index(after: q)...].split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            func decode(_ s: Substring) -> String {
                let plus = s.replacingOccurrences(of: "+", with: " ")
                return plus.removingPercentEncoding ?? plus
            }
            let key = decode(kv[0])
            if result[key] == nil { result[key] = kv.count > 1 ? decode(kv[1]) : "" }
        }
        return result
    }
}

/// One request per connection.
public struct HTTPRequestParser {
    public enum Event: Equatable {
        case head(HTTPRequestHead)
        case body(Data)
        case end
    }

    private enum State {
        case head
        case fixed(remaining: UInt64)
        case chunkSize
        case chunkData(remaining: UInt64)
        case chunkDataEnd
        case trailers
        case done
    }

    public let maxHeadBytes: Int
    public let maxBodyBytes: UInt64
    private var state: State = .head
    private var buffer: [UInt8] = []
    private var bodyBytes: UInt64 = 0

    public init(maxHeadBytes: Int = 16 * 1024, maxBodyBytes: UInt64 = Limits.maxSession + 1024 * 1024) {
        self.maxHeadBytes = maxHeadBytes
        self.maxBodyBytes = maxBodyBytes
    }

    public var isComplete: Bool { if case .done = state { return true } else { return false } }

    public mutating func feed(_ data: Data) throws -> [Event] {
        // body bytes with nothing buffered pass on as slices (no copy through the buffer)
        if case let .fixed(remaining) = state, buffer.isEmpty, !data.isEmpty {
            var events: [Event] = []
            let n = Int(min(UInt64(data.count), remaining))
            try emit(data.prefix(n), into: &events)
            let left = remaining - UInt64(n)
            if left == 0 { state = .done; events.append(.end) } else { state = .fixed(remaining: left) }
            return events
        }
        buffer.append(contentsOf: data)
        var events: [Event] = []
        while true {
            switch state {
            case .done:
                buffer.removeAll()
                return events
            case .head:
                guard let end = ByteSearch.find([13, 10, 13, 10], in: buffer) else {
                    if buffer.count > maxHeadBytes { throw HTTPParseError.headTooLarge }
                    return events
                }
                if end + 4 > maxHeadBytes { throw HTTPParseError.headTooLarge }
                let head = try HTTPRequestParser.parseHead(Array(buffer[0..<end]))
                buffer.removeFirst(end + 4)
                events.append(.head(head))
                state = try bodyState(for: head)
                if case .done = state { events.append(.end) }
            case let .fixed(remaining):
                if buffer.isEmpty { return events }
                let n = Int(min(UInt64(buffer.count), remaining))
                try emit(Data(buffer[0..<n]), into: &events)
                buffer.removeFirst(n)
                let left = remaining - UInt64(n)
                if left == 0 { state = .done; events.append(.end) } else { state = .fixed(remaining: left); return events }
            case .chunkSize:
                guard let line = takeLine() else { return events }
                let sizeText = line.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                guard !sizeText.isEmpty, sizeText.count <= 16, let size = UInt64(sizeText, radix: 16) else {
                    throw HTTPParseError.badRequest("Bad chunk size")
                }
                state = size == 0 ? .trailers : .chunkData(remaining: size)
            case let .chunkData(remaining):
                if buffer.isEmpty { return events }
                let n = Int(min(UInt64(buffer.count), remaining))
                try emit(Data(buffer[0..<n]), into: &events)
                buffer.removeFirst(n)
                let left = remaining - UInt64(n)
                if left == 0 { state = .chunkDataEnd } else { state = .chunkData(remaining: left); return events }
            case .chunkDataEnd:
                if buffer.count < 2 { return events }
                guard buffer[0] == 13, buffer[1] == 10 else { throw HTTPParseError.badRequest("Bad chunk end") }
                buffer.removeFirst(2)
                state = .chunkSize
            case .trailers:
                guard let line = takeLine() else { return events }
                if line.isEmpty { state = .done; events.append(.end) }
            }
        }
    }

    public func finish() throws {
        if !isComplete { throw HTTPParseError.truncated }
    }

    private mutating func emit(_ bytes: Data, into events: inout [Event]) throws {
        bodyBytes += UInt64(bytes.count)
        if bodyBytes > maxBodyBytes { throw HTTPParseError.bodyTooLarge }
        events.append(.body(bytes))
    }

    private mutating func takeLine() -> String? {
        guard let i = ByteSearch.find([13, 10], in: buffer) else {
            return nil
        }
        let line = String(decoding: buffer[0..<i], as: UTF8.self)
        buffer.removeFirst(i + 2)
        return line
    }

    private func bodyState(for head: HTTPRequestHead) throws -> State {
        if let te = head.header("Transfer-Encoding") {
            let codings = te.lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard codings == ["chunked"] else { throw HTTPParseError.unsupportedTransferEncoding }
            return .chunkSize
        }
        if let cl = head.header("Content-Length") {
            guard let n = UInt64(cl.trimmingCharacters(in: .whitespaces)) else {
                throw HTTPParseError.badRequest("Bad Content-Length")
            }
            if n > maxBodyBytes { throw HTTPParseError.bodyTooLarge }
            return n == 0 ? .done : .fixed(remaining: n)
        }
        return .done
    }

    static func parseHead(_ bytes: [UInt8]) throws -> HTTPRequestHead {
        let text = String(decoding: bytes, as: UTF8.self)
        var lines = text.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { throw HTTPParseError.badRequest("Empty request") }
        let requestLine = lines.removeFirst()
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            throw HTTPParseError.badRequest("Bad request line")
        }
        var headers: [(String, String)] = []
        for line in lines where !line.isEmpty {
            if line.first == " " || line.first == "\t" {
                guard let last = headers.popLast() else { throw HTTPParseError.badRequest("Bad header") }
                headers.append((last.0, last.1 + " " + line.trimmingCharacters(in: .whitespaces)))
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { throw HTTPParseError.badRequest("Bad header") }
            let name = String(line[..<colon])
            guard !name.isEmpty, !name.contains(" ") else { throw HTTPParseError.badRequest("Bad header") }
            headers.append((name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        return HTTPRequestHead(method: String(parts[0]), target: String(parts[1]), version: String(parts[2]), headers: headers)
    }
}

enum ByteSearch {
    static func find(_ pattern: [UInt8], in bytes: [UInt8], from: Int = 0) -> Int? {
        let n = bytes.count, m = pattern.count
        guard m > 0, n - from >= m else { return nil }
        let first = pattern[0]
        return bytes.withUnsafeBufferPointer { b -> Int? in
            pattern.withUnsafeBufferPointer { p -> Int? in
                var i = from
                let last = n - m
                while i <= last {
                    if b[i] == first {
                        var j = 1
                        while j < m && b[i + j] == p[j] { j += 1 }
                        if j == m { return i }
                    }
                    i += 1
                }
                return nil
            }
        }
    }
}
