import Foundation

/// Keeps a walkable chain to every known or granted descendant, even through blocked ancestors.
public enum Fold {
    public static func children(of path: String, known: [String], cached: [String], granted: Set<String>) -> [String] {
        let base = PathUtil.canonical(path)
        var seen: Set<String> = [base]  // a directory never lists itself
        var out: [String] = []
        func add(_ p: String) {
            let c = PathUtil.canonical(p)
            if seen.insert(c).inserted { out.append(PathUtil.standardize(p)) }
        }
        for p in known { add(p) }
        for p in cached { add(p) }
        let prefix = base == "/" ? "/" : base + "/"
        for g in granted where g.hasPrefix(prefix) {
            if let first = g.dropFirst(prefix.count).split(separator: "/").first {
                add(prefix + first)   // one step toward the granted path
            }
        }
        return out
    }
}
