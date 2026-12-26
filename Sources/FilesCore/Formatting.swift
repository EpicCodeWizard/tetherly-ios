import Foundation

/// Byte sizes the way Windows Explorer prints them.
public enum ByteFormat {
    /// StrFormatByteSize style: three significant digits, truncated, unit switches at 1000.
    public static func short(_ bytes: Int64) -> String {
        if bytes < 1000 { return bytes == 1 ? "1 byte" : "\(max(bytes, 0)) bytes" }
        let units = ["KB", "MB", "GB", "TB", "PB", "EB"]
        var value = Double(bytes) / 1024
        var unit = 0
        while value >= 1000 && unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        let text: String
        if value < 10 {
            text = String(format: "%.2f", (value * 100).rounded(.down) / 100)
        } else if value < 100 {
            text = String(format: "%.1f", (value * 10).rounded(.down) / 10)
        } else {
            text = String(format: "%.0f", value.rounded(.down))
        }
        return "\(text) \(units[unit])"
    }

    public static func full(_ bytes: Int64) -> String {
        if bytes < 1000 { return "\(grouped(bytes)) bytes" }
        return "\(short(bytes)) (\(grouped(bytes)) bytes)"
    }

    public static func grouped(_ n: Int64) -> String {
        let digits = String(n.magnitude)
        var out = ""
        for (i, ch) in digits.enumerated() {
            if i > 0 && (digits.count - i) % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return n < 0 ? "-" + out : out
    }

    public static func items(_ n: Int) -> String {
        n == 1 ? "1 item" : "\(grouped(Int64(n))) items"
    }
}

public enum UniqueName {
    public static func make(_ base: String, ext: String = "", existing: Set<String>) -> String {
        let lower = Set(existing.map { $0.lowercased() })
        let suffix = ext.isEmpty ? "" : "." + ext
        var candidate = base + suffix
        var n = 2
        while lower.contains(candidate.lowercased()) {
            candidate = "\(base) (\(n))\(suffix)"
            n += 1
        }
        return candidate
    }

    /// "a.txt" pasted where "a.txt" exists becomes "a - Copy.txt", then "a - Copy (2).txt".
    public static func copy(of name: String, existing: Set<String>) -> String {
        let lower = Set(existing.map { $0.lowercased() })
        if !lower.contains(name.lowercased()) { return name }
        let ext = FileTypes.fileExtension(name)
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        let originalExt = ext.isEmpty ? "" : String(name.suffix(ext.count))
        return make(stem + " - Copy", ext: originalExt, existing: existing)
    }
}

public enum CSV {
    /// RFC 4180 field: quoted when it holds a comma, quote or line break.
    public static func field(_ s: String) -> String {
        if s.contains(",") || s.contains("\"") || s.contains("\n") || s.contains("\r") {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }
}
