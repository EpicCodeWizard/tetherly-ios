import Foundation

// All user-facing text lives in en.json next to this file, grouped by screen. Keys are dotted
// paths into it ("setup.scanHint"); `{name}` in a value is filled from the params.

/// The text for `key`, with each `{param}` replaced. A missing key asserts in debug builds and
/// shows the key itself in release.
public func L(_ key: String, _ params: [String: String] = [:]) -> String {
    guard var s = L10n.table[key] else {
        #if DEBUG
        assertionFailure("L10n: missing key \(key)")
        #endif
        return key
    }
    for (name, value) in params {
        s = s.replacingOccurrences(of: "{\(name)}", with: value)
    }
    return s
}

public enum L10n {
    /// Every key in en.json, flattened to dotted paths. Parsed once, on first use.
    public static let table: [String: String] = load()

    public static func has(_ key: String) -> Bool { table[key] != nil }

    static func load() -> [String: String] {
        guard let url = fileURL(),
              let data = try? Data(contentsOf: url) else {
            #if DEBUG
            assertionFailure("L10n: en.json not found")
            #endif
            return [:]
        }
        return parse(data)
    }

    public static func parse(_ data: Data) -> [String: String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            #if DEBUG
            assertionFailure("L10n: en.json does not parse")
            #endif
            return [:]
        }
        var out: [String: String] = [:]
        flatten(root, prefix: "", into: &out)
        return out
    }

    private static func flatten(_ node: [String: Any], prefix: String, into out: inout [String: String]) {
        for (k, v) in node {
            let path = prefix.isEmpty ? k : "\(prefix).\(k)"
            if let s = v as? String {
                out[path] = s
            } else if let d = v as? [String: Any] {
                flatten(d, prefix: path, into: &out)
            }
        }
    }

    /// The app carries the resource bundle; the share extension sits in the app's PlugIns folder
    /// and reads the app's copy. Bundle.module is not used on iOS: it traps when the bundle is
    /// missing, and in the extension it would be.
    private static func fileURL() -> URL? {
        let name = "Tetherly_L10n"
        let fm = FileManager.default
        let main = Bundle.main.bundleURL
        let candidates = [
            main.appendingPathComponent("\(name).bundle/en.json"),
            main.appendingPathComponent("\(name).resources/en.json"),
            main.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("\(name).bundle/en.json"),
        ]
        if let hit = candidates.first(where: { fm.fileExists(atPath: $0.path) }) { return hit }
        #if os(Linux)
        return Bundle.module.url(forResource: "en", withExtension: "json")
        #else
        return nil
        #endif
    }
}
