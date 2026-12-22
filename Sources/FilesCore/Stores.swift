import Foundation

public struct JSONStore<T: Codable>: Sendable {
    public let url: URL

    public init(url: URL) {
        self.url = url
    }

    public func load() -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    public func save(_ value: T) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(value).write(to: url, options: .atomic)
    }
}

public struct SavedLocation: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var bookmark: Data
    public var path: String
    public var added: Date
}

public struct LocationList: Codable, Sendable {
    public var items: [SavedLocation] = []

    public init(items: [SavedLocation] = []) {
        self.items = items
    }

    @discardableResult
    public mutating func add(name: String, bookmark: Data, path: String, now: Date = Date(),
                             id: String = UUID().uuidString) -> SavedLocation {
        if let i = items.firstIndex(where: { $0.path == path }) {
            items[i].bookmark = bookmark
            return items[i]
        }
        let unique = UniqueName.make(name, existing: Set(items.map(\.name)))
        let item = SavedLocation(id: id, name: unique, bookmark: bookmark, path: path, added: now)
        items.append(item)
        return item
    }

    public mutating func remove(id: String) {
        items.removeAll { $0.id == id }
    }

    public mutating func rename(id: String, to name: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        let others = Set(items.filter { $0.id != id }.map(\.name))
        items[i].name = UniqueName.make(name, existing: others)
    }

    public mutating func update(id: String, bookmark: Data, path: String) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].bookmark = bookmark
        items[i].path = path
    }

    public func item(_ id: String) -> SavedLocation? {
        items.first { $0.id == id }
    }
}
