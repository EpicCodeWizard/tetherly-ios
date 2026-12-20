import Foundation

public enum SortKey: String, Codable, CaseIterable, Sendable {
    case name, modified, type, size

    public var title: String {
        switch self {
        case .name: return "Name"
        case .modified: return "Date modified"
        case .type: return "Type"
        case .size: return "Size"
        }
    }
}

public enum EntrySort {
    /// Explorer order: folders first ascending, last descending; names compare like StrCmpLogicalW.
    public static func sorted(_ entries: [Entry], by key: SortKey, ascending: Bool) -> [Entry] {
        let asc = entries.sorted { a, b in
            if a.isFolder != b.isFolder { return a.isFolder }
            let r = compare(a, b, key)
            if r != .orderedSame { return r == .orderedAscending }
            let n = natural(a.name, b.name)
            if n != .orderedSame { return n == .orderedAscending }
            return a.id < b.id
        }
        return ascending ? asc : asc.reversed()
    }

    private static func compare(_ a: Entry, _ b: Entry, _ key: SortKey) -> ComparisonResult {
        switch key {
        case .name: return natural(a.name, b.name)
        case .type: return natural(a.typeName, b.typeName)
        case .size: return order(a.size ?? -1, b.size ?? -1)
        case .modified: return order(a.modified ?? .distantPast, b.modified ?? .distantPast)
        }
    }

    private static func order<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }

    public static func natural(_ a: String, _ b: String) -> ComparisonResult {
        let x = Array(a.lowercased().unicodeScalars)
        let y = Array(b.lowercased().unicodeScalars)
        var i = 0, j = 0
        while i < x.count && j < y.count {
            let dx = isDigit(x[i]), dy = isDigit(y[j])
            if dx && dy {
                var ei = i, ej = j
                while ei < x.count && isDigit(x[ei]) { ei += 1 }
                while ej < y.count && isDigit(y[ej]) { ej += 1 }
                var si = i, sj = j
                while si < ei - 1 && x[si] == "0" { si += 1 }
                while sj < ej - 1 && y[sj] == "0" { sj += 1 }
                let lx = ei - si, ly = ej - sj
                if lx != ly { return lx < ly ? .orderedAscending : .orderedDescending }
                for k in 0..<lx where x[si + k] != y[sj + k] {
                    return x[si + k].value < y[sj + k].value ? .orderedAscending : .orderedDescending
                }
                i = ei
                j = ej
            } else {
                if x[i] != y[j] { return x[i].value < y[j].value ? .orderedAscending : .orderedDescending }
                i += 1
                j += 1
            }
        }
        if x.count - i != y.count - j { return (x.count - i) < (y.count - j) ? .orderedAscending : .orderedDescending }
        return a < b ? .orderedAscending : (a > b ? .orderedDescending : .orderedSame)
    }

    private static func isDigit(_ s: Unicode.Scalar) -> Bool { s.value >= 48 && s.value <= 57 }
}
