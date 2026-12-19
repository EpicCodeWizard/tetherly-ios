import Foundation
import L10n

public enum PairingInputError: Error, Sendable, Equatable {
    case empty, notPairingLink, wrongVersion, missingHost, badHost, badPort, missingToken, badToken, badName

    public var message: String {
        switch self {
        case .empty: return L("clipboard.pairingError.empty")
        case .notPairingLink: return L("clipboard.pairingError.notPairingLink")
        case .wrongVersion: return L("clipboard.pairingError.wrongVersion")
        case .missingHost: return L("clipboard.pairingError.missingHost")
        case .badHost: return L("clipboard.pairingError.badHost")
        case .badPort: return L("clipboard.pairingError.badPort")
        case .missingToken: return L("clipboard.pairingError.missingToken")
        case .badToken: return L("clipboard.pairingError.badToken")
        case .badName: return L("clipboard.pairingError.badName")
        }
    }
}

public enum PairingLink {
    public static let version = "2"
    public static var defaultName: String { L("clipboard.statusText.connection.defaultName") }

    public static func parse(_ text: String) -> Result<PairingRecord, PairingInputError> {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .failure(.empty) }
        guard let comps = URLComponents(string: trimmed),
              comps.scheme?.lowercased() == "clipbridge",
              comps.host?.lowercased() == "pair" else { return .failure(.notPairingLink) }
        var values: [String: String] = [:]
        for item in comps.queryItems ?? [] where values[item.name] == nil {
            values[item.name] = item.value ?? ""
        }
        if let v = values["v"], v != version { return .failure(.wrongVersion) }
        return validate(name: values["name"] ?? "", host: values["host"] ?? "",
                        port: values["port"] ?? "", token: values["token"] ?? "")
    }

    public static func validate(name: String, host: String, port: String, token: String)
        -> Result<PairingRecord, PairingInputError> {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.isEmpty { return .failure(.missingHost) }
        if !isValidHost(host) { return .failure(.badHost) }
        guard let portValue = UInt16(port), portValue > 0 else { return .failure(.badPort) }
        if token.isEmpty { return .failure(.missingToken) }
        if token.count > 512 || token.contains(where: { $0.isWhitespace || $0.isNewline }) {
            return .failure(.badToken)
        }
        if name.count > Limits.maxName { return .failure(.badName) }
        return .success(PairingRecord(pcName: name.isEmpty ? defaultName : name,
                                      host: host, port: portValue, token: token))
    }

    public static func url(for record: PairingRecord) -> URL {
        var comps = URLComponents()
        comps.scheme = "clipbridge"
        comps.host = "pair"
        comps.percentEncodedQueryItems = [
            URLQueryItem(name: "v", value: version),
            URLQueryItem(name: "name", value: encode(record.pcName)),
            URLQueryItem(name: "host", value: encode(record.host)),
            URLQueryItem(name: "port", value: String(record.port)),
            URLQueryItem(name: "token", value: encode(record.token)),
        ]
        // components built from a scheme, host and encoded query always form a URL
        return comps.url ?? URL(string: "clipbridge://pair")!
    }

    public static func url(name: String, host: String, port: String, token: String)
        -> Result<URL, PairingInputError> {
        validate(name: name, host: host, port: port, token: token).map(url(for:))
    }

    /// IPv4, bracketless IPv6 or a DNS name.
    public static func isValidHost(_ host: String) -> Bool {
        if host.count > 253 { return false }
        if host.contains(":") {
            // an optional zone suffix ("%en0") follows the address
            let address = host.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)[0]
            return address.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
                && address.filter { $0 == ":" }.count >= 2
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isASCIIDigit) }) {
            return labels.count == 4 && labels.allSatisfy { (Int($0) ?? 256) <= 255 }
        }
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63 && label.first != "-" && label.last != "-"
                && label.allSatisfy { ($0.isASCII && ($0.isLetter || $0.isNumber)) || $0 == "-" }
        }
    }

    static let unreserved: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return set
    }()

    static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }
}

extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
