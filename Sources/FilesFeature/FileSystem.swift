import Foundation
import UIKit
import TetherCore
import L10n

enum FileSystem {
    static let keys: [URLResourceKey] = [
        .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .totalFileAllocatedSizeKey,
        .contentModificationDateKey, .creationDateKey, .isHiddenKey, .isUbiquitousItemKey,
        .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
    ]

    static var container: URL { URL(fileURLWithPath: NSHomeDirectory()) }
    static var documents: URL { container.appendingPathComponent("Documents") }
    static var received: URL { documents.appendingPathComponent("Received") }
    static var scans: URL { documents.appendingPathComponent("Scans") }
    static var support: URL { container.appendingPathComponent("Library/Application Support/Tether") }
    static var metricKit: URL { container.appendingPathComponent("Library/Application Support/MetricKit") }

    static func prepareFolders() {
        for u in [documents, received, support, metricKit] {
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        }
    }


    static func knownChildren(of path: String) -> [String] {
        SystemPaths.children(of: path)
    }

    /// list() renders exactly this set, so it also decides whether the folder is openable.
    static func foldedChildren(of path: String, store: AccessStore?, grantedRoots: Set<String> = []) -> [String] {
        // deduped by canonical path across the /private symlink
        Fold.children(of: path, known: knownChildren(of: path),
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
        let known = knownChildren(of: path)
        if !probe.isDirectory && known.isEmpty {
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


    static let wellKnown = SystemPaths.known

    static func appFolders(book: AddressBook) -> [(String, Address)] {
        [(L("files.fs.appFolders.appStorage"), .app(.container, [])),
         (L("files.fs.appFolders.documents"), .app(.container, ["Documents"])),
         (L("files.fs.appFolders.received"), .app(.container, ["Documents", "Received"])),
         (L("files.fs.appFolders.scans"), .app(.container, ["Documents", "Scans"])),
         (L("files.fs.appFolders.library"), .app(.container, ["Library"])),
         (L("files.fs.appFolders.applicationSupport"), .app(.container, ["Library", "Application Support"])),
         (L("files.fs.appFolders.caches"), .app(.container, ["Library", "Caches"])),
         (L("files.fs.appFolders.preferences"), .app(.container, ["Library", "Preferences"])),
         ("tmp", .app(.container, ["tmp"])),
         (L("files.fs.appFolders.appBundle"), .app(.bundle, [])),
         (L("files.fs.appFolders.appBundleContainer"), book.normalize(path: Bundle.main.bundleURL.deletingLastPathComponent().path)),
         (L("files.fs.appFolders.dataContainers"), book.normalize(path: container.deletingLastPathComponent().path))]
    }

    static func probeEntry(title: String, path: String, address: Address, group: String, store: AccessStore) -> Entry {
        let r = store.state(path)
        var note = r.status == .readable ? L("files.fs.readable") : (r.reason ?? r.status.label)
        if let t = r.linkTarget { note += L("files.fs.linkToSuffix", ["target": t]) }
        let blocked = r.blocked
        let isDir = r.isDirectory || (r.status != .readable && !path.contains("."))
        return Entry(
            id: group + ":" + path, name: title, isFolder: isDir,
            size: r.isDirectory || r.status == .missing ? nil : r.size,
            typeName: blocked ? r.status.label : (r.isDirectory ? (r.isSymlink ? L("files.fs.linkToFolder") : L("files.fs.fileFolder")) : nil),
            icon: isDir ? .folder : nil,
            target: r.isDirectory ? .address(address) : .file(path),
            denied: blocked ? note : nil,
            note: blocked ? nil : note,
            group: group, isSymlink: r.isSymlink,
            itemCount: r.isDirectory ? r.childCount : nil,
            details: [Detail(L("files.details.path"), path), Detail(L("files.details.probe"), r.status.label),
                      Detail("errno", r.errno == 0 ? "0" : Errno.describe(r.errno))]
        )
    }


    static func prewarmSystem(store: AccessStore, book: AddressBook, grantedRoots: Set<String>) -> [Address: Listing] {
        var warm: [Address: Listing] = [:]
        for raw in ["/"] + wellKnown {
            let p = PathUtil.standardize(raw)
            let addr = book.normalize(path: p)
            if warm[addr] != nil { continue }
            let listing: Listing
            if let rec = store.cached(p), rec.blocked {
                listing = foldedListing(path: p, store: store, grantedRoots: grantedRoots) { addr.appending($0) ?? .home }
            } else {
                listing = list(url: URL(fileURLWithPath: p), store: store, grantedRoots: grantedRoots) { addr.appending($0) ?? .home }
            }
            warm[addr] = listing
        }
        return warm
    }

    static func drives() -> [DriveInfo] {
        var out: [DriveInfo] = []
        let keys: Set<URLResourceKey> = [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                         .volumeAvailableCapacityForImportantUsageKey, .volumeLocalizedNameKey,
                                         .volumeLocalizedFormatDescriptionKey]
        for (name, url) in [(L("files.fs.dataVolume"), container), (L("files.fs.systemVolume"), URL(fileURLWithPath: "/"))] {
            guard let v = try? url.resourceValues(forKeys: keys), let total = v.volumeTotalCapacity else { continue }
            let free = Int64(v.volumeAvailableCapacity ?? 0)
            out.append(DriveInfo(name: name + (v.volumeLocalizedName.map { " (\($0))" } ?? ""),
                                 total: Int64(total), free: free,
                                 important: v.volumeAvailableCapacityForImportantUsage ?? free,
                                 fsType: v.volumeLocalizedFormatDescription ?? statfsType(url.path)))
        }
        return out
    }

    static func statfsType(_ path: String) -> String {
        var s = statfs()
        guard statfs(path, &s) == 0 else { return "" }
        return withUnsafeBytes(of: s.f_fstypename) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }


    static func search(in url: URL, query: String, store: AccessStore?, grantedRoots: Set<String> = [], child: @escaping (String) -> Address,
                       limit: Int = 3000, cancelled: () -> Bool) -> [Entry] {
        var out: [Entry] = []
        guard let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys, options: [],
                                                      errorHandler: { _, _ in true }) else { return [] }
        let base = url.standardizedFileURL.path
        for case let item as URL in en {
            if cancelled() || out.count >= limit { break }
            guard item.lastPathComponent.localizedCaseInsensitiveContains(query) else { continue }
            let rel = String(item.standardizedFileURL.path.dropFirst(base.count)).split(separator: "/").map(String.init)
            var e = entry(for: item, store: store, grantedRoots: grantedRoots, child: { _ in child(rel.joined(separator: "/")) })
            if e.isFolder { e.target = .address(child(rel.joined(separator: "/"))) }
            e.note = L("files.fs.inFolder", ["folder": rel.dropLast().isEmpty ? url.lastPathComponent : rel.dropLast().joined(separator: "/")])
            out.append(e)
        }
        return out
    }


    static func properties(path: String) -> [(String, [Detail])] {
        let fm = FileManager.default
        let url = URL(fileURLWithPath: path)
        var general: [Detail] = []
        var security: [Detail] = []
        let attrs = (try? fm.attributesOfItem(atPath: path)) ?? [:]
        let rv = try? url.resourceValues(forKeys: [.contentTypeKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey,
                                                   .contentAccessDateKey, .isExcludedFromBackupKey, .fileProtectionKey,
                                                   .isUbiquitousItemKey, .isDirectoryKey, .fileSizeKey,
                                                   .creationDateKey, .contentModificationDateKey])
        let isDir = rv?.isDirectory ?? ((attrs[.type] as? FileAttributeType) == .typeDirectory)
        general.append(Detail(L("files.details.type"), rv?.contentType?.localizedDescription ?? FileTypes.describe(name: url.lastPathComponent, isFolder: isDir).name))
        general.append(Detail(L("files.details.location"), url.deletingLastPathComponent().path))
        if !isDir {
            if let s = rv?.fileSize { general.append(Detail(L("files.details.size"), ByteFormat.full(Int64(s)))) }
            if let s = rv?.totalFileAllocatedSize ?? rv?.fileAllocatedSize { general.append(Detail(L("files.details.sizeOnDisk"), ByteFormat.full(Int64(s)))) }
        }
        if let d = rv?.creationDate { general.append(Detail(L("files.details.created"), DateFormatter.longExplorer.string(from: d))) }
        if let d = rv?.contentModificationDate { general.append(Detail(L("files.details.modified"), DateFormatter.longExplorer.string(from: d))) }
        if let d = rv?.contentAccessDate { general.append(Detail(L("files.details.accessed"), DateFormatter.longExplorer.string(from: d))) }
        let acc = PathProbe.access(path)
        var flags: [String] = []
        if !acc.write { flags.append(L("files.fs.attr.readOnly")) }
        if url.lastPathComponent.hasPrefix(".") { flags.append(L("files.fs.attr.hidden")) }
        if rv?.isExcludedFromBackup == true { flags.append(L("files.fs.attr.excludedFromBackup")) }
        if rv?.isUbiquitousItem == true { flags.append(L("files.fs.attr.iCloudItem")) }
        general.append(Detail(L("files.details.attributes"), flags.isEmpty ? L("files.fs.attr.none") : flags.joined(separator: ", ")))

        if let m = PathProbe.mode(path) {
            security.append(Detail(L("files.details.permissions"), PathProbe.permissionString(mode: m) + String(format: " (%o)", m & 0o7777)))
        }
        if let o = attrs[.ownerAccountName] as? String { security.append(Detail(L("files.details.owner"), o + ((attrs[.ownerAccountID] as? NSNumber).map { " (\($0))" } ?? ""))) }
        if let g = attrs[.groupOwnerAccountName] as? String { security.append(Detail(L("files.details.group"), g + ((attrs[.groupOwnerAccountID] as? NSNumber).map { " (\($0))" } ?? ""))) }
        security.append(Detail(L("files.details.thisAppCan"), [acc.read ? L("files.fs.access.read") : nil, acc.write ? L("files.fs.access.write") : nil, acc.execute ? (isDir ? L("files.fs.access.traverse") : L("files.fs.access.execute")) : nil]
            .compactMap { $0 }.joined(separator: ", ").ifEmpty(L("files.fs.access.nothing"))))
        let probe = PathProbe.probe(path, sampleFiles: isDir ? 8 : 0)
        security.append(Detail(L("files.details.probe"), probe.reason ?? probe.status.label))
        if let p = rv?.fileProtection { security.append(Detail(L("files.details.dataProtection"), protectionName(p))) }
        if let inode = attrs[.systemFileNumber] as? NSNumber { security.append(Detail(L("files.details.inode"), "\(inode)")) }
        if let dev = attrs[.systemNumber] as? NSNumber { security.append(Detail(L("files.details.device"), "\(dev)")) }
        if let links = attrs[.referenceCount] as? NSNumber { security.append(Detail(L("files.details.hardLinks"), "\(links)")) }
        if let dest = try? fm.destinationOfSymbolicLink(atPath: path) { security.append(Detail(L("files.details.linkTarget"), dest)) }
        return [("General", general), ("Security", security)]
    }

    static func protectionName(_ p: URLFileProtection) -> String {
        switch p {
        case .complete: return L("files.fs.protection.complete")
        case .completeUnlessOpen: return L("files.fs.protection.completeUnlessOpen")
        case .completeUntilFirstUserAuthentication: return L("files.fs.protection.untilFirstUnlock")
        case .none: return L("files.fs.protection.none")
        default: return p.rawValue
        }
    }

    static func folderTotals(_ url: URL, cancelled: () -> Bool) -> (bytes: Int64, onDisk: Int64, files: Int, folders: Int, errors: Int) {
        var bytes: Int64 = 0, disk: Int64 = 0, files = 0, folders = 0, errors = 0
        let en = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey],
                                                options: [], errorHandler: { _, _ in errors += 1; return true })
        while let item = en?.nextObject() as? URL {
            if cancelled() { break }
            let rv = try? item.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .totalFileAllocatedSizeKey])
            if rv?.isDirectory == true { folders += 1 } else {
                files += 1
                bytes += Int64(rv?.fileSize ?? 0)
                disk += Int64(rv?.totalFileAllocatedSize ?? 0)
            }
        }
        return (bytes, disk, files, folders, errors)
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
