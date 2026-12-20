import Foundation

/// One HTTP/1.1 response. The server always closes the connection after it.
public struct HTTPResponse: Sendable, Equatable {
    public enum Body: Sendable, Equatable {
        case data(Data)
        case file(URL, size: UInt64)
    }

    public var status: Int
    public var headers: [(String, String)]
    public var body: Body

    public init(status: Int = 200, headers: [(String, String)] = [], body: Body = .data(Data())) {
        self.status = status; self.headers = headers; self.body = body
    }

    public static func == (a: HTTPResponse, b: HTTPResponse) -> Bool {
        a.status == b.status && a.body == b.body && a.headers.count == b.headers.count
            && zip(a.headers, b.headers).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    public static func json(_ value: JSONValue, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, headers: [("Content-Type", "application/json; charset=utf-8")], body: .data(value.encoded()))
    }

    public func header(_ name: String) -> String? {
        let lower = name.lowercased()
        return headers.first { $0.0.lowercased() == lower }?.1
    }

    public var contentLength: UInt64 {
        switch body {
        case let .data(d): return UInt64(d.count)
        case let .file(_, size): return size
        }
    }

    /// Status line and headers; adds Content-Length, Cache-Control and Connection: close.
    public func serializedHead() -> Data {
        var text = "HTTP/1.1 \(status) \(HTTPResponse.reason(for: status))\r\n"
        for (name, value) in headers where !["content-length", "connection"].contains(name.lowercased()) {
            text += "\(name): \(value)\r\n"
        }
        text += "Content-Length: \(contentLength)\r\n"
        text += "Cache-Control: no-store\r\n"
        text += "Connection: close\r\n\r\n"
        return Data(text.utf8)
    }

    public func serialized() -> Data {
        var out = serializedHead()
        if case let .data(d) = body { out.append(d) }
        return out
    }

    static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 413: return "Payload Too Large"
        case 415: return "Unsupported Media Type"
        case 500: return "Internal Server Error"
        case 501: return "Not Implemented"
        default: return "Status"
        }
    }
}
