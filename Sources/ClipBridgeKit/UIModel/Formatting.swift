import Foundation

public enum UIFormat {
    /// "0 B", "512 B", "1.5 KB", "12 MB", "1.2 GB" (decimal units, like Files).
    public static func bytes(_ count: Int64) -> String {
        if count < 1000 { return "\(max(count, 0)) B" }
        let units = ["KB", "MB", "GB", "TB"]
        var value = Double(count) / 1000
        var unit = 0
        while value >= 999.5 && unit < units.count - 1 {
            value /= 1000
            unit += 1
        }
        return "\(oneDecimal(value)) \(units[unit])"
    }

    public static func duration(ms: Int) -> String {
        if ms < 1000 { return "\(max(ms, 0)) ms" }
        return "\(oneDecimal(Double(ms) / 1000)) s"
    }

    public static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }

    public static func relative(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 45 { return "Just now" }
        let minutes = (seconds + 30) / 60
        if minutes < 60 { return "\(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) h ago" }
        return "\(hours / 24) d ago"
    }

    public static func uti(_ uti: String) -> String {
        switch uti {
        case UTI.plainText, "public.plain-text", "public.text": return "plain text"
        case UTI.url: return "link"
        case UTI.html: return "HTML"
        case UTI.rtf: return "rich text"
        case UTI.png: return "PNG"
        case UTI.jpeg: return "JPEG"
        case "public.heic": return "HEIC"
        case UTI.data: return "data"
        default:
            if uti.hasPrefix(UTI.windowsPrefix) {
                return "Windows " + String(uti.dropFirst(UTI.windowsPrefix.count))
            }
            return uti
        }
    }

    public static func utiList(_ utis: [String]) -> String {
        var seen = Set<String>()
        let names = utis.map(uti).filter { seen.insert($0).inserted }
        return names.isEmpty ? "None" : names.joined(separator: ", ")
    }

    static func oneDecimal(_ value: Double) -> String {
        let tenths = Int((value * 10).rounded())
        if tenths >= 100 { return "\(Int(value.rounded()))" }
        return tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
    }
}
