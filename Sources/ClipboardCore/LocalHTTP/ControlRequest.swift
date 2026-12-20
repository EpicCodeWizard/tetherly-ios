import Foundation

/// Multipart parts may point at temp files the server deletes afterwards.
public struct ControlRequest: Sendable {
    public var method: String
    public var path: String
    public var query: [String: String]
    public var contentType: String?
    public var parts: [MultipartPart]
    public var body: Data
    public var headers: [(String, String)]
    /// The body exactly as received, first `ControlRequestReader.rawCaptureLimit` bytes (debug log only).
    public var rawBody = Data()
    public var rawBodySize: UInt64 = 0

    public init(method: String, path: String, query: [String: String] = [:], contentType: String? = nil,
                parts: [MultipartPart] = [], body: Data = Data(), headers: [(String, String)] = []) {
        self.method = method; self.path = path; self.query = query; self.contentType = contentType
        self.parts = parts; self.body = body; self.headers = headers
    }

    public var tempFiles: [URL] {
        parts.compactMap { if case let .file(url, _) = $0.body { return url } else { return nil } }
    }
}

public struct ControlRequestReader {
    /// Shortcuts sends a text-only Form url-encoded, so this must hold a large text clipboard.
    public static let maxPlainBody = 32 * 1024 * 1024

    /// Shortcuts uses multipart only when a Form has a File field; otherwise it sends url-encoded fields.
    public static func textParts(contentType: String?, body: Data) -> [MultipartPart] {
        let ct = (contentType ?? "").lowercased()
        func part(_ name: String, _ value: String) -> MultipartPart {
            MultipartPart(name: name, filename: nil, contentType: nil, body: .data(Data(value.utf8)))
        }
        if ct.hasPrefix("application/x-www-form-urlencoded") {
            let text = String(decoding: body, as: UTF8.self)
            return text.split(separator: "&", omittingEmptySubsequences: true).compactMap { pair in
                let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                func decode(_ s: Substring) -> String {
                    let spaced = s.replacingOccurrences(of: "+", with: " ")
                    return spaced.removingPercentEncoding ?? spaced
                }
                guard let k = kv.first else { return nil }
                return part(decode(k), kv.count > 1 ? decode(kv[1]) : "")
            }
        }
        if ct.hasPrefix("application/json"),
           let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            return obj.keys.sorted().compactMap { k in
                switch obj[k] {
                case let s as String: return part(k, s)
                case let n as NSNumber: return part(k, n.stringValue)
                default: return nil
                }
            }
        }
        return []
    }

    public static let rawCaptureLimit = 64 * 1024

    private var http: HTTPRequestParser
    private var raw = Data()
    private var rawSize: UInt64 = 0
    private var head: HTTPRequestHead?
    private var multipart: MultipartParser?
    private var plain = Data()
    private let spillThreshold: Int
    private let tempDirectory: URL
    private var result: ControlRequest?

    public init(spillThreshold: Int = MultipartParser.defaultSpill, tempDirectory: URL = FileManager.default.temporaryDirectory) {
        http = HTTPRequestParser()
        self.spillThreshold = spillThreshold
        self.tempDirectory = tempDirectory
    }

    public mutating func feed(_ data: Data) throws -> ControlRequest? {
        if let result { return result }
        do {
            for event in try http.feed(data) {
                switch event {
                case let .head(h):
                    head = h
                    if h.method == "POST", let boundary = MultipartParser.boundary(fromContentType: h.header("Content-Type")) {
                        multipart = try MultipartParser(boundary: boundary, spillThreshold: spillThreshold,
                                                        tempDirectory: tempDirectory)
                    }
                case let .body(chunk):
                    rawSize += UInt64(chunk.count)
                    if raw.count < ControlRequestReader.rawCaptureLimit {
                        raw.append(chunk.prefix(ControlRequestReader.rawCaptureLimit - raw.count))
                    }
                    if multipart != nil {
                        try multipart!.feed(chunk)
                    } else {
                        plain.append(chunk)
                        if plain.count > ControlRequestReader.maxPlainBody { throw HTTPParseError.bodyTooLarge }
                    }
                case .end:
                    guard let h = head else { throw HTTPParseError.badRequest("No head") }
                    var parts = try multipart?.finish() ?? []
                    if multipart == nil, h.method == "POST", !plain.isEmpty {
                        parts = ControlRequestReader.textParts(contentType: h.header("Content-Type"), body: plain)
                    }
                    multipart = nil
                    result = ControlRequest(method: h.method, path: h.path, query: h.query,
                                            contentType: h.header("Content-Type"), parts: parts, body: plain,
                                            headers: h.headers)
                    result?.rawBody = raw
                    result?.rawBodySize = rawSize
                }
            }
        } catch {
            discard()
            throw error
        }
        return result
    }

    /// Call at end of stream; throws when the request was cut short.
    public mutating func finish() throws -> ControlRequest {
        if let result { return result }
        discard()
        throw HTTPParseError.truncated
    }

    public mutating func discard() {
        multipart?.discard()
        multipart = nil
    }
}
