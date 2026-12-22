import Foundation
import OSLog
import UIKit
import FilesCore
import L10n

let log = Logger(subsystem: "com.tetherly.dev", category: "files")

enum FileSystem {
    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .totalFileAllocatedSizeKey,
        .contentModificationDateKey, .creationDateKey, .isHiddenKey, .isUbiquitousItemKey,
        .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
    ]

    static var container: URL { URL(fileURLWithPath: NSHomeDirectory()) }
    static var documents: URL { container.appendingPathComponent("Documents") }
    static var received: URL { documents.appendingPathComponent("Received") }
    static var support: URL { container.appendingPathComponent("Library/Application Support/Tether") }

    static func prepareFolders() {
        for u in [documents, received, support] {
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
    }

    /// list() renders exactly this set, so it also decides whether the folder is openable.
    static func foldedChildren(of path: String, store: AccessStore?, grantedRoots: Set<String> = []) -> [String] {
        // deduped by canonical path across the /private symlink
        Fold.children(of: path, known: [],
                      cached: store?.cachedChildren(path) ?? [], granted: grantedRoots)
    }

    /// No file I/O: built from the cache, so it opens synchronously.
    static func foldedListing(path: String, store: AccessStore, grantedRoots: Set<String>, child: (String) -> Address) -> Listing {
        var listing = Listing()
        let rec = store.cached(path) ?? AccessRecord(status: .denied, isDirectory: true)
        let folded = foldedChildren(of: path, store: store, grantedRoots: grantedRoots)
        listing.entries = folded.map { cp in
            foldedEntry(path: cp, store: store, grantedRoots: grantedRoots,
                        address: child((cp as NSString).lastPathComponent))
        }
        listing.writable = false
        if listing.entries.isEmpty {
            // shown in place with a banner, never a full-screen error
            listing.banner = Banner(text: L("files.fs.blockedEmpty", ["reason": rec.reason.map { " (\($0))" } ?? ""]))
        } else {
            listing.banner = Banner(text: L("files.fs.blockedPartial", ["reason": rec.reason.map { " (\($0))" } ?? ""]))
        }
        return listing
    }

    static func foldedEntry(path: String, store: AccessStore, grantedRoots: Set<String>, address: Address) -> Entry {
        let rec = store.cached(path) ?? store.state(path)
        let name = (path as NSString).lastPathComponent
        let isDir = rec.isDirectory || (rec.status != .readable && !name.contains("."))
        var denied: String?
        var restricted: String?
        var inaccessible = false
        var itemCount: Int? = rec.isDirectory ? rec.childCount : nil
        if rec.blocked {
            let reason = rec.reason ?? rec.status.label
            if isDir {
                let folded = foldedChildren(of: path, store: store, grantedRoots: grantedRoots)
                if folded.isEmpty { denied = reason } else { restricted = reason; itemCount = folded.count }
                let sp = PathUtil.canonical(path)
                let grantedRelated = grantedRoots.contains { g in sp == g || g.hasPrefix(sp + "/") || sp.hasPrefix(g + "/") }
                inaccessible = !(store.isReachable(path) || grantedRelated)
            } else {
                denied = reason
                inaccessible = true
            }
        }
        let typeName = rec.blocked ? rec.status.label : (rec.isDirectory ? (rec.isSymlink ? L("files.fs.linkToFolder") : L("files.fs.fileFolder")) : nil)
        return Entry(
            id: path, name: name, isFolder: isDir,
            size: rec.isDirectory ? nil : (rec.size > 0 ? rec.size : nil),
            typeName: typeName, icon: isDir ? .folder : nil,
            target: isDir ? .address(address) : .file(path),
            denied: denied, restricted: isDir ? restricted : nil,
            inaccessible: inaccessible, isSymlink: rec.isSymlink, itemCount: isDir ? itemCount : nil,
            details: [Detail(L("files.details.path"), path), Detail(L("files.details.probe"), rec.status.label),
                      Detail("errno", rec.errno == 0 ? "0" : Errno.describe(rec.errno))]
        )
    }

    static func list(url: URL, store: AccessStore?, grantedRoots: Set<String> = [], child: (String) -> Address) -> Listing {
        var listing = Listing()
        let path = PathUtil.standardize(url.path)
        let probe = store?.state(path) ?? PathProbe.probe(path).record
        if !probe.isDirectory {
            listing.banner = Banner(text: probe.blocked
                ? L("files.fs.blockedLocation", ["reason": probe.reason.map { " (\($0))" } ?? ""])
                : L("files.fs.isFile"))
            return listing
        }
        var entries: [Entry] = []
        // dedup across the /private symlink; seeding the own path stops "/" listing itself
        var present: Set<String> = [PathUtil.canonical(path)]
        let listable = probe.status == .readable || probe.status == .listOnly
        if listable {
            let urls: [URL]
            if let found = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: []) {
                urls = found
            } else {
                urls = PathProbe.list(path).names.map { url.appendingPathComponent($0) }
            }
            for u in urls where present.insert(PathUtil.canonical(u.path)).inserted {
                entries.append(entry(for: u, store: store, grantedRoots: grantedRoots, child: child))
            }
        }
        // fold in known, cached and granted-chain children not already listed
        for cp in foldedChildren(of: path, store: store, grantedRoots: grantedRoots)
        where present.insert(PathUtil.canonical(cp)).inserted {
            entries.append(entry(for: URL(fileURLWithPath: cp), store: store, grantedRoots: grantedRoots, child: child))
        }
        // nothing to fold: an empty folder with a banner; the user goes up
        if entries.isEmpty && !listable {
            listing.banner = Banner(text: L("files.fs.blockedEmpty", ["reason": probe.reason.map { " (\($0))" } ?? ""]))
            return listing
        }
        listing.entries = entries
        listing.folderURL = url
        listing.writable = PathProbe.isWritable(path)
        if !listable {
            listing.banner = Banner(text: L("files.fs.blockedPartial", ["reason": probe.reason.map { " (\($0))" } ?? ""]))
        } else if probe.status == .listOnly {
            listing.banner = Banner(text: L("files.fs.listOnly"))
        } else if !listing.writable {
            listing.banner = Banner(text: L("files.fs.readOnly"))
        }
        return listing
    }

    static func entry(for url: URL, store: AccessStore? = nil, grantedRoots: Set<String> = [], child: (String) -> Address, group: String? = nil) -> Entry {
        let name = url.lastPathComponent
        let rv = try? url.resourceValues(forKeys: Set(keys))
        var isDir = rv?.isDirectory ?? false
        let isLink = rv?.isSymbolicLink ?? false
        var denied: String?
        var restricted: String?
        var itemCount: Int?
        var record: AccessRecord?
        if rv == nil {
            let p = PathProbe.probe(url.path, sampleFiles: isDir ? 4 : 0)
            isDir = p.isDirectory
            record = p.record
        }
        if isLink {
            var d: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &d) { isDir = d.boolValue }
        }
        if record == nil {
            if let store {
                if isDir {
                    record = store.state(url.path)
                } else if let cached = store.cached(url.path) {
                    record = cached
                } else if !PathProbe.isReadable(url.path) {
                    let r = PathProbe.probe(url.path, sampleFiles: 0).record
                    store.put(url.path, r)
                    record = r
                }
            } else if !PathProbe.isReadable(url.path) {
                record = PathProbe.probe(url.path, sampleFiles: isDir ? 4 : 0).record
            }
        }
        // Per path, never inherited. A blocked directory opens only when it has a child to show
        // (exactly what list() renders), so it never opens into a "not accessible" page.
        if let r = record {
            if isDir { itemCount = r.childCount }
            if r.blocked {
                let reason = r.reason ?? r.status.label
                if isDir {
                    let folded = foldedChildren(of: url.path, store: store, grantedRoots: grantedRoots)
                    let openable = AccessStyle.directoryOpenable(
                        status: r.status, hasKnownChildren: !folded.isEmpty, hasReadableDescendant: false)
                    if openable {
                        restricted = reason
                        if itemCount == nil { itemCount = folded.count }
                    } else {
                        denied = reason
                    }
                } else {
                    denied = reason
                }
            }
        }
        // hidden by default: unreadable files and blocked dirs with no readable content below
        var inaccessible = false
        if let r = record, r.blocked {
            if !isDir {
                inaccessible = true
            } else {
                let sp = PathUtil.canonical(url.path)
                let grantedRelated = grantedRoots.contains { g in sp == g || g.hasPrefix(sp + "/") || sp.hasPrefix(g + "/") }
                let readableUnder = store?.isReachable(url.path) ?? false
                inaccessible = !(grantedRelated || readableUnder)
            }
        }
        var cloud: CloudState?
        if rv?.isUbiquitousItem == true {
            if rv?.ubiquitousItemIsDownloading == true { cloud = .downloading }
            else if rv?.ubiquitousItemDownloadingStatus == .notDownloaded { cloud = .notDownloaded }
            else { cloud = .downloaded }
        }
        return Entry(
            id: url.path, name: name, isFolder: isDir,
            size: isDir ? nil : rv?.fileSize.map(Int64.init),
            modified: rv?.contentModificationDate, created: rv?.creationDate,
            target: isDir ? .address(child(name)) : .file(url.path),
            denied: denied, restricted: isDir ? restricted : nil, group: group,
            isHidden: name.hasPrefix(".") || rv?.isHidden == true,
            inaccessible: inaccessible,
            isSymlink: isLink, cloud: cloud, itemCount: isDir ? itemCount : nil
        )
    }
}

extension String {
    func ifEmpty(_ fallback: String) -> String { isEmpty ? fallback : self }
}

/// Temp files for virtual items, so QuickLook and the share sheet get a URL.
enum Exports {
    static func folder() -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("Exports/\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    static func write(_ data: Data, name: String) throws -> URL {
        let url = folder().appendingPathComponent(safe(name))
        try data.write(to: url, options: .atomic)
        return url
    }

    static func write(_ text: String, name: String) throws -> URL {
        try write(Data(text.utf8), name: name)
    }

    static func safe(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return cleaned.trimmingCharacters(in: .whitespaces).ifEmpty(L("files.fs.untitled"))
    }
}

extension DateFormatter {
    /// "11/4/2026 3:05 PM" in the user's locale.
    static let explorer: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()
}

func explorerDate(_ d: Date?) -> String {
    guard let d else { return "" }
    return DateFormatter.explorer.string(from: d)
}
