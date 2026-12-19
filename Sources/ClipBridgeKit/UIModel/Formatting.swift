import Foundation
import L10n

public enum UIFormat {
    /// "0 B", "512 B", "1.5 KB", "12 MB", "1.2 GB" (decimal units, like Files).
    public static func bytes(_ count: Int64) -> String {
        if count < 1000 { return L("clipboard.format.bytes", ["n": "\(max(count, 0))"]) }
        let units = 4
        var value = Double(count) / 1000
        var unit = 0
        while value >= 999.5 && unit < units - 1 {
            value /= 1000
            unit += 1
        }
        let n = oneDecimal(value)
        switch unit {
        case 0: return L("clipboard.format.kilobytes", ["n": n])
        case 1: return L("clipboard.format.megabytes", ["n": n])
        case 2: return L("clipboard.format.gigabytes", ["n": n])
        default: return L("clipboard.format.terabytes", ["n": n])
        }
    }

    public static func duration(ms: Int) -> String {
        if ms < 1000 { return L("clipboard.format.milliseconds", ["n": "\(max(ms, 0))"]) }
        return L("clipboard.format.seconds", ["n": oneDecimal(Double(ms) / 1000)])
    }

    public static func items(_ count: Int) -> String {
        count == 1 ? L("clipboard.format.oneItem") : L("clipboard.format.items", ["n": "\(count)"])
    }

    public static func relative(_ date: Date, now: Date) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 45 { return L("clipboard.format.justNow") }
        let minutes = (seconds + 30) / 60
        if minutes < 60 { return L("clipboard.format.minutesAgo", ["n": "\(minutes)"]) }
        let hours = minutes / 60
        if hours < 24 { return L("clipboard.format.hoursAgo", ["n": "\(hours)"]) }
        return L("clipboard.format.daysAgo", ["n": "\(hours / 24)"])
    }

    public static func uti(_ uti: String) -> String {
        switch uti {
        case UTI.plainText, "public.plain-text", "public.text": return L("clipboard.format.uti.plainText")
        case UTI.url: return L("clipboard.format.uti.link")
        case UTI.html: return L("clipboard.format.uti.html")
        case UTI.rtf: return L("clipboard.format.uti.richText")
        case UTI.png: return L("clipboard.format.uti.png")
        case UTI.jpeg: return L("clipboard.format.uti.jpeg")
        case "public.heic": return L("clipboard.format.uti.heic")
        case UTI.data: return L("clipboard.format.uti.data")
        default:
            if uti.hasPrefix(UTI.windowsPrefix) {
                return L("clipboard.format.uti.windows", ["name": String(uti.dropFirst(UTI.windowsPrefix.count))])
            }
            return uti
        }
    }

    public static func utiList(_ utis: [String]) -> String {
        var seen = Set<String>()
        let names = utis.map(uti).filter { seen.insert($0).inserted }
        return names.isEmpty ? L("clipboard.format.none") : names.joined(separator: ", ")
    }

    static func oneDecimal(_ value: Double) -> String {
        let tenths = Int((value * 10).rounded())
        if tenths >= 100 { return "\(Int(value.rounded()))" }
        return tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
    }
}
