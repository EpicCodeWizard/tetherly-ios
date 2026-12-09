import Foundation

public struct CloudItem: Sendable, Equatable {
    public var name: String
    public var isDir: Bool
    public var size: Int64
    public var downloaded: Bool
    public var modified: Date?
    public init(name: String, isDir: Bool, size: Int64 = 0, downloaded: Bool = true, modified: Date? = nil) {
        self.name = name
        self.isDir = isDir
        self.size = size
        self.downloaded = downloaded
        self.modified = modified
    }
}

/// A not-downloaded item is still listed and hydrates on read.
public enum CloudMap {
    public static func entries(_ items: [CloudItem], under base: String) -> [Entry] {
        items.map { it in
            let path = base.hasSuffix("/") ? base + it.name : base + "/" + it.name
            return Entry(id: path, name: it.name, isFolder: it.isDir,
                         size: it.isDir ? nil : it.size, modified: it.modified,
                         target: it.isDir ? .address(.path(path)) : .file(path),
                         note: it.downloaded ? nil : "iCloud, not downloaded")
        }
    }
}
