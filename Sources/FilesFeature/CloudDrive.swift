import Foundation
import TetherCore

/// iCloud Drive for the mirror. A free Apple ID cannot sign the iCloud Documents entitlement, so
/// the live query finds nothing; picked Locations are the working path.
enum CloudDrive {
    static var containerURL: URL? { FileManager.default.url(forUbiquityContainerIdentifier: nil) }
    static var isAvailable: Bool { containerURL != nil }

    static let unavailableReason =
        "iCloud Drive can't be read directly here: a free Apple ID can't sign the iCloud entitlement. "
        + "Add iCloud Drive as a Location (the \u{201C}...\u{201D} menu) to browse it."

    static func entries(_ items: [CloudItem], under base: String) -> [Entry] {
        CloudMap.entries(items, under: base)
    }

    static func unavailableEntry(under base: String) -> Entry {
        Entry(id: base + "/#icloud-unavailable", name: "iCloud Drive unavailable.txt", isFolder: false,
              target: .virtual("note|icloud"), denied: unavailableReason, inaccessible: true,
              details: [Detail("Why", unavailableReason)])
    }

    /// Needs the iCloud entitlement (paid account); returns [] otherwise.
    static func live(relativePath: String = "", timeout: TimeInterval = 5) -> [CloudItem] {
        guard let container = containerURL else { return [] }
        let base = (relativePath.isEmpty ? container : container.appendingPathComponent(relativePath)).path
        let sem = DispatchSemaphore(value: 0)
        let g = Gatherer()
        DispatchQueue.main.async {
            g.query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
            g.query.predicate = NSPredicate(format: "%K BEGINSWITH %@", NSMetadataItemPathKey, base)
            g.observer = NotificationCenter.default.addObserver(
                forName: .NSMetadataQueryDidFinishGathering, object: g.query, queue: .main) { _ in
                g.query.disableUpdates()
                var items: [CloudItem] = []
                for i in 0..<g.query.resultCount {
                    guard let m = g.query.result(at: i) as? NSMetadataItem,
                          let path = m.value(forAttribute: NSMetadataItemPathKey) as? String else { continue }
                    guard (path as NSString).deletingLastPathComponent == base else { continue }   // direct children only
                    let size = (m.value(forAttribute: NSMetadataItemFSSizeKey) as? NSNumber)?.int64Value ?? 0
                    let status = m.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
                    var isDir: ObjCBool = false
                    FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
                    items.append(CloudItem(name: (path as NSString).lastPathComponent, isDir: isDir.boolValue,
                                           size: size, downloaded: status == NSMetadataUbiquitousItemDownloadingStatusCurrent,
                                           modified: m.value(forAttribute: NSMetadataItemFSContentChangeDateKey) as? Date))
                }
                g.query.stop()
                if let o = g.observer { NotificationCenter.default.removeObserver(o) }
                g.items = items
                sem.signal()
            }
            g.query.start()
        }
        return sem.wait(timeout: .now() + timeout) == .timedOut ? [] : g.items
    }

    private final class Gatherer: @unchecked Sendable {
        let query = NSMetadataQuery()
        var observer: NSObjectProtocol?
        var items: [CloudItem] = []
    }
}
