import SwiftUI
import TetherCore
import L10n

enum ViewMode: String, CaseIterable, Codable {
    case extraLarge, large, medium, small, list, details, tiles, content

    var title: String {
        switch self {
        case .extraLarge: return L("files.viewMode.extraLarge")
        case .large: return L("files.viewMode.large")
        case .medium: return L("files.viewMode.medium")
        case .small: return L("files.viewMode.small")
        case .list: return L("files.viewMode.list")
        case .details: return L("files.viewMode.details")
        case .tiles: return L("files.viewMode.tiles")
        case .content: return L("files.viewMode.content")
        }
    }

    var symbol: String {
        switch self {
        case .extraLarge, .large: return "square.grid.2x2"
        case .medium: return "square.grid.3x3"
        case .small: return "square.grid.4x3.fill"
        case .list: return "list.bullet"
        case .details: return "list.bullet.rectangle"
        case .tiles: return "rectangle.grid.1x2"
        case .content: return "text.below.photo"
        }
    }
}

enum BannerAction: Equatable {
    case request(String)
    case openSettings
    case limitedPhotos
    case addLocation
    case scan

    var title: String {
        switch self {
        case .request: return L("files.banner.request")
        case .openSettings: return L("files.banner.openSettings")
        case .limitedPhotos: return L("files.banner.limitedPhotos")
        case .addLocation: return L("files.banner.addLocation")
        case .scan: return L("files.banner.scan")
        }
    }
}

struct Banner: Equatable {
    var text: String
    var action: BannerAction?
}

struct DriveInfo: Equatable {
    var name: String
    var total: Int64
    var free: Int64
    var important: Int64
    var fsType: String
}

struct Listing {
    var entries: [Entry] = []
    var banner: Banner?
    var folderURL: URL?
    var writable = false
    var drives: [DriveInfo] = []
    var titles: [String: String] = [:]
}

struct ClipItems {
    var entries: [Entry]
    var cut: Bool
}

struct AlertInfo: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

struct RenameRequest: Identifiable {
    let id = UUID()
    var entry: Entry
    var text: String
}

struct PropertiesTarget: Identifiable {
    let id = UUID()
    var entries: [Entry]
    var folder: Address?
}

@MainActor @Observable
final class ExplorerTab: Identifiable {
    let id = UUID()
    var address: Address
    var back: [Address] = []
    var forward: [Address] = []
    var listing = Listing()
    var loading = false
    var selection: Set<String> = []
    var sortKey: SortKey = .name
    var ascending = true
    var viewMode: ViewMode = .details
    var filter = ""
    var searchResults: [Entry]?
    var searching = false
    var loadToken = UUID()
    var searchTask: Task<Void, Never>?
    private(set) var visible: [Entry] = []

    init(address: Address) {
        self.address = address
    }

    func recompute(showHidden: Bool, showInaccessible: Bool) {
        var items = searchResults ?? listing.entries
        if !showHidden { items = items.filter { !$0.isHidden } }
        if !showInaccessible { items = items.filter { !$0.inaccessible } }
        let q = filter.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty && searchResults == nil {
            items = items.filter { $0.name.localizedCaseInsensitiveContains(q) }
        }
        let hasGroups = items.contains { $0.group != nil }
        if hasGroups {
            var order: [String] = []
            var buckets: [String: [Entry]] = [:]
            for e in items {
                let g = e.group ?? ""
                if buckets[g] == nil { order.append(g) }
                buckets[g, default: []].append(e)
            }
            visible = order.flatMap { EntrySort.sorted(buckets[$0] ?? [], by: sortKey, ascending: ascending) }
        } else {
            visible = EntrySort.sorted(items, by: sortKey, ascending: ascending)
        }
        let ids = Set(visible.map(\.id))
        selection = selection.intersection(ids)
    }

    var selectedEntries: [Entry] {
        visible.filter { selection.contains($0.id) }
    }
}
