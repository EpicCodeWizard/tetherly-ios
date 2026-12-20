import Foundation

public struct AccessRecord: Codable, Hashable, Sendable {
    public var status: ProbeStatus
    public var errno: Int32
    public var isDirectory: Bool
    public var isSymlink: Bool
    public var childCount: Int?
    public var size: Int64
    public var linkTarget: String?
    public var probed: Date

    public init(status: ProbeStatus, errno: Int32 = 0, isDirectory: Bool = false, isSymlink: Bool = false,
                childCount: Int? = nil, size: Int64 = 0, linkTarget: String? = nil, probed: Date = Date()) {
        self.status = status
        self.errno = errno
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.childCount = childCount
        self.size = size
        self.linkTarget = linkTarget
        self.probed = probed
    }

    public var blocked: Bool { status == .denied || status == .visibleOnly || status == .missing }

    public var reason: String? {
        if status == .readable || status == .listOnly { return nil }
        if errno == 0 { return status.label }
        return "\(status.label): \(Errno.describe(errno))"
    }
}

/// Records keyed by standardized path; an OS version change rebuilds the cache.
public struct AccessCache: Codable, Sendable {
    public var osVersion: String
    public var schema: Int
    public var complete: Bool
    public var builtAt: Date?
    public var records: [String: AccessRecord]

    public init(osVersion: String = "", schema: Int = 0, complete: Bool = false, builtAt: Date? = nil,
                records: [String: AccessRecord] = [:]) {
        self.osVersion = osVersion
        self.schema = schema
        self.complete = complete
        self.builtAt = builtAt
        self.records = records
    }

    public var count: Int { records.count }

    public func get(_ path: String) -> AccessRecord? { records[PathUtil.standardize(path)] }

    public func has(_ path: String) -> Bool { records[PathUtil.standardize(path)] != nil }

    public mutating func set(_ path: String, _ record: AccessRecord) {
        records[PathUtil.standardize(path)] = record
    }

    public mutating func remove(_ path: String) {
        records[PathUtil.standardize(path)] = nil
    }

    public mutating func removeSubtree(_ path: String) {
        let base = PathUtil.standardize(path)
        let prefix = base == "/" ? "/" : base + "/"
        // in place: filter would copy every record on each call
        records[base] = nil
        let gone = records.keys.filter { $0.hasPrefix(prefix) }
        for k in gone { records[k] = nil }
    }

    public func hasReadableDescendant(_ path: String) -> Bool {
        let base = PathUtil.canonical(path)
        let prefix = base == "/" ? "/" : base + "/"
        for (key, rec) in records where rec.status == .readable || rec.status == .listOnly {
            if PathUtil.canonical(key).hasPrefix(prefix) { return true }
        }
        return false
    }

    public func children(of dir: String) -> [String] {
        let base = PathUtil.standardize(dir)
        let prefix = base == "/" ? "/" : base + "/"
        return records.keys.filter { key in
            guard key.hasPrefix(prefix), key != base else { return false }
            return !key.dropFirst(prefix.count).contains("/")
        }
    }

    /// Returns true if the OS version changed and the cache was cleared.
    @discardableResult
    public mutating func adopt(osVersion version: String) -> Bool {
        guard osVersion != version else { return false }
        osVersion = version
        complete = false
        builtAt = nil
        records.removeAll()
        return true
    }
}

/// Enablement comes from each path's own probe; a denied parent never disables a child.
public enum AccessStyle {
    public static func blocked(_ status: ProbeStatus) -> Bool {
        status == .denied || status == .visibleOnly || status == .missing
    }

    public static func directoryOpenable(status: ProbeStatus, hasKnownChildren: Bool, hasReadableDescendant: Bool) -> Bool {
        if status == .readable || status == .listOnly { return true }
        return hasKnownChildren || hasReadableDescendant
    }

    /// A denied leaf, or a denied directory with no way down: greyed and non-interactive.
    public static func deadEnd(isDirectory: Bool, status: ProbeStatus, hasKnownChildren: Bool, hasReadableDescendant: Bool) -> Bool {
        guard blocked(status) else { return false }
        if !isDirectory { return true }
        return !(hasKnownChildren || hasReadableDescendant)
    }
}
