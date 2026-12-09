import Foundation

public struct ICSEvent: Sendable {
    public var uid: String
    public var title: String
    public var start: Date
    public var end: Date?
    public var allDay: Bool
    public var location: String?
    public var notes: String?
    public var url: String?
    public var modified: Date?

    public init(uid: String, title: String, start: Date, end: Date?, allDay: Bool = false,
                location: String? = nil, notes: String? = nil, url: String? = nil, modified: Date? = nil) {
        self.uid = uid
        self.title = title
        self.start = start
        self.end = end
        self.allDay = allDay
        self.location = location
        self.notes = notes
        self.url = url
        self.modified = modified
    }
}

public struct ICSTodo: Sendable {
    public var uid: String
    public var title: String
    public var due: Date?
    public var completed: Date?
    public var isCompleted: Bool
    public var priority: Int
    public var notes: String?

    public init(uid: String, title: String, due: Date? = nil, completed: Date? = nil,
                isCompleted: Bool = false, priority: Int = 0, notes: String? = nil) {
        self.uid = uid
        self.title = title
        self.due = due
        self.completed = completed
        self.isCompleted = isCompleted
        self.priority = priority
        self.notes = notes
    }
}

/// Minimal RFC 5545 writer: CRLF lines, escaped text, folded at 75 octets.
public enum ICS {
    public static func calendar(name: String?, events: [ICSEvent], todos: [ICSTodo] = [],
                                now: Date = Date(), timeZone: TimeZone = .current) -> String {
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Tether//Tether Files//EN", "CALSCALE:GREGORIAN"]
        if let name { lines.append("X-WR-CALNAME:" + escape(name)) }
        let stamp = utc(now)
        for e in events {
            lines.append("BEGIN:VEVENT")
            lines.append("UID:" + escape(e.uid))
            lines.append("DTSTAMP:" + stamp)
            if e.allDay {
                lines.append("DTSTART;VALUE=DATE:" + day(e.start, timeZone))
                let end = e.end.map { max($0, e.start) } ?? e.start
                let next = Calendar(identifier: .gregorian).date(byAdding: .day, value: 1, to: dayStart(end, timeZone)) ?? end
                lines.append("DTEND;VALUE=DATE:" + day(next, timeZone))
            } else {
                lines.append("DTSTART:" + utc(e.start))
                if let end = e.end { lines.append("DTEND:" + utc(end)) }
            }
            lines.append("SUMMARY:" + escape(e.title))
            if let l = e.location, !l.isEmpty { lines.append("LOCATION:" + escape(l)) }
            if let n = e.notes, !n.isEmpty { lines.append("DESCRIPTION:" + escape(n)) }
            if let u = e.url, !u.isEmpty { lines.append("URL:" + u) }
            if let m = e.modified { lines.append("LAST-MODIFIED:" + utc(m)) }
            lines.append("END:VEVENT")
        }
        for t in todos {
            lines.append("BEGIN:VTODO")
            lines.append("UID:" + escape(t.uid))
            lines.append("DTSTAMP:" + stamp)
            lines.append("SUMMARY:" + escape(t.title))
            if let d = t.due { lines.append("DUE:" + utc(d)) }
            lines.append("STATUS:" + (t.isCompleted ? "COMPLETED" : "NEEDS-ACTION"))
            if let c = t.completed { lines.append("COMPLETED:" + utc(c)) }
            if t.priority > 0 { lines.append("PRIORITY:\(t.priority)") }
            if let n = t.notes, !n.isEmpty { lines.append("DESCRIPTION:" + escape(n)) }
            lines.append("END:VTODO")
        }
        lines.append("END:VCALENDAR")
        return lines.map(fold).joined(separator: "\r\n") + "\r\n"
    }

    public static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case ";": out += "\\;"
            case ",": out += "\\,"
            case "\n", "\r\n": out += "\\n"
            case "\r": continue
            default: out.append(ch)
            }
        }
        return out
    }

    /// Never splits inside a UTF-8 sequence.
    public static func fold(_ line: String) -> String {
        if line.utf8.count <= 75 { return line }
        var parts: [String] = []
        var current = ""
        var bytes = 0
        var limit = 75
        for scalar in line.unicodeScalars {
            let n = String(scalar).utf8.count
            if bytes + n > limit {
                parts.append(current)
                current = ""
                bytes = 0
                limit = 74
            }
            current.unicodeScalars.append(scalar)
            bytes += n
        }
        parts.append(current)
        return parts.joined(separator: "\r\n ")
    }

    static func utc(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        return f.string(from: d)
    }

    static func day(_ d: Date, _ tz: TimeZone) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = tz
        f.dateFormat = "yyyyMMdd"
        return f.string(from: d)
    }

    static func dayStart(_ d: Date, _ tz: TimeZone) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        return cal.startOfDay(for: d)
    }
}
