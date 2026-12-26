import Foundation

/// `errorDescription` is short sentence-case text for the UI.
public enum PairingError: Error, Sendable, Equatable, LocalizedError {
    case notPairingURL
    case unsupportedVersion
    case missingField(String)
    case badPort
    case badToken

    public var errorDescription: String? {
        switch self {
        case .notPairingURL: return "This is not a Tetherly pairing code"
        case .unsupportedVersion: return "This pairing code needs a newer version of the app"
        case .missingField: return "This pairing code is incomplete"
        case .badPort: return "This pairing code has an invalid port"
        case .badToken: return "This pairing code has an invalid token"
        }
    }
}

/// `tetherly://pair?v=2&name=&host=&port=&token=`
public enum PairingURL {
    public static let scheme = "tetherly"
    /// The hosted Send Clipboard shortcut still opens `clipbridge://start` and `clipbridge://send?full=1`.
    public static let legacyScheme = "clipbridge"
    public static let version = "2"

    /// The clipboard's control URLs (start, send, receive, pair) under either scheme.
    public static func accepts(_ url: URL) -> Bool {
        guard let s = url.scheme?.lowercased() else { return false }
        return s == scheme || s == legacyScheme
    }

    public static func parse(_ url: URL) throws -> PairingRecord {
        guard url.scheme?.lowercased() == scheme,
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.host?.lowercased() == "pair" else { throw PairingError.notPairingURL }
        var q: [String: String] = [:]
        for item in c.queryItems ?? [] {
            guard q[item.name] == nil else { throw PairingError.notPairingURL }
            q[item.name] = item.value ?? ""
        }
        guard let v = q["v"] else { throw PairingError.missingField("v") }
        guard v == version else { throw PairingError.unsupportedVersion }
        func field(_ k: String) throws -> String {
            guard let s = q[k]?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else {
                throw PairingError.missingField(k)
            }
            return s
        }
        let name = try field("name"), host = try field("host"), portText = try field("port"), token = try field("token")
        guard portText.allSatisfy({ $0.isASCII && $0.isNumber }), let p = Int(portText), (1...65535).contains(p) else {
            throw PairingError.badPort
        }
        guard isValidToken(token) else { throw PairingError.badToken }
        return PairingRecord(pcName: name, host: host, port: UInt16(p), token: token)
    }

    public static func parse(_ text: String) throws -> PairingRecord {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw PairingError.notPairingURL
        }
        return try parse(url)
    }

    public static func make(_ r: PairingRecord) -> URL {
        let s = "\(scheme)://pair?v=\(version)&name=\(encode(r.pcName))&host=\(encode(r.host))"
            + "&port=\(r.port)&token=\(encode(r.token))"
        return URL(string: s)!
    }

    /// 32 bytes as base64url without padding: 43 chars of `A-Z a-z 0-9 - _`.
    public static func isValidToken(_ t: String) -> Bool {
        t.utf8.count == 43 && t.utf8.allSatisfy { b in
            (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x5F
        }
    }

    /// Percent-encodes everything except RFC 3986 unreserved characters.
    static func encode(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            let unreserved = (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39)
                || b == 0x2D || b == 0x2E || b == 0x5F || b == 0x7E
            if unreserved { out.unicodeScalars.append(Unicode.Scalar(b)) } else { out += "%" + Hex.lower([b]).uppercased() }
        }
        return out
    }
}
