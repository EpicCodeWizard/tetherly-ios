import Foundation
import Network
import Photos
import UIKit
import TetherCore

protocol LibraryProvider: AnyObject {
    var id: String { get }
    var title: String { get }
    var icon: IconKind { get }
    func list(_ comps: [String]) async -> Listing
    func materialize(_ key: String) async throws -> URL
    func requestAccess() async
    /// Exact bytes of a small serialized leaf, used for both its size and its content so a cloud
    /// placeholder gets the right size. Must be deterministic. nil for streamed assets.
    func leafData(_ key: String) async -> Data?
    /// Declared in the protocol so a call through the existential reaches the provider's override.
    func streamContent(_ key: String) -> TFSGrowingLeaf?
}

extension LibraryProvider {
    func leafData(_ key: String) async -> Data? { nil }
    func streamContent(_ key: String) -> TFSGrowingLeaf? { nil }
}

struct ProviderError: LocalizedError {
    var message: String
    var errorDescription: String? { message }
}

/// Every PHAssetResource (original, RAW, Live Photo video, edits) is its own file.
final class PhotosProvider: LibraryProvider {
    let id = "photos"
    let title = "Photos"
    let icon = IconKind.libraryPhotos

    static var status: PHAuthorizationStatus { PHPhotoLibrary.authorizationStatus(for: .readWrite) }

    init() {
        if Self.status == .authorized || Self.status == .limited {
            PhotoResourceCache.shared.warmInBackground()
        }
    }

    func requestAccess() async {
        let st = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        if st == .authorized || st == .limited {
            PhotoResourceCache.shared.warmInBackground()
        }
    }

    func accessBanner() -> Banner? {
        switch Self.status {
        case .authorized: return nil
        case .limited: return Banner(text: "Limited access: only the photos you picked are shown.", action: .limitedPhotos)
        case .notDetermined: return Banner(text: "Tether Files needs permission to show your photos.", action: .request(id))
        default: return Banner(text: "Access to Photos is off for Tether Files.", action: .openSettings)
        }
    }

    func list(_ comps: [String]) async -> Listing {
        var listing = Listing()
        listing.banner = accessBanner()
        let st = Self.status
        guard st == .authorized || st == .limited else { return listing }
        func folder(_ cid: String, _ name: String, _ count: Int?, icon: IconKind = .folder) -> Entry {
            Entry(id: cid, name: name, isFolder: true, icon: icon, target: .address(.library(id, comps + [cid])),
                  note: count.map { ByteFormat.items($0) })
        }
        switch comps.first {
        case nil:
            let images = PHAsset.fetchAssets(with: .image, options: nil).count
            let videos = PHAsset.fetchAssets(with: .video, options: nil).count
            let opts = PHFetchOptions()
            opts.predicate = NSPredicate(format: "favorite == YES")
            listing.entries = [
                folder("all", "All photos and videos", PHAsset.fetchAssets(with: nil).count),
                folder("images", "Photos", images),
                folder("videos", "Videos", videos),
                folder("favorites", "Favorites", PHAsset.fetchAssets(with: opts).count),
                folder("albums", "Albums", nil),
                folder("types", "Media types", nil),
                folder("smart", "Smart albums", nil),
                Entry(id: "meta", name: "Photo library metadata.json", isFolder: false, target: .virtual("photos|meta")),
            ]
            listing.titles = ["all": "All photos and videos", "images": "Photos", "videos": "Videos",
                              "favorites": "Favorites", "albums": "Albums", "smart": "Smart albums", "types": "Media types"]
        case "albums", "smart":
            let type: PHAssetCollectionType = comps[0] == "albums" ? .album : .smartAlbum
            if comps.count == 1 {
                let cols = PHAssetCollection.fetchAssetCollections(with: type, subtype: .any, options: nil)
                var out: [Entry] = []
                cols.enumerateObjects { c, _, _ in
                    // a full fetch per album took ~40 s on a large library: use the estimate, and a one-row
                    // fetch to test emptiness (smart albums usually have no estimate)
                    let estimate = c.estimatedAssetCount
                    let count: Int? = estimate == NSNotFound ? nil : estimate
                    if type == .smartAlbum {
                        let probe = PHFetchOptions()
                        probe.fetchLimit = 1
                        if (count ?? PHAsset.fetchAssets(in: c, options: probe).count) == 0 { return }
                    }
                    let cid = Address.escape(c.localIdentifier)
                    let name = c.localizedTitle ?? "Untitled album"
                    out.append(Entry(id: cid, name: name, isFolder: true, modified: c.endDate, created: c.startDate,
                                     target: .address(.library(self.id, comps + [cid])), note: count.map { ByteFormat.items($0) }))
                    listing.titles[cid] = name
                }
                listing.entries = out
            } else {
                let lid = Address.unescape(comps[1])
                guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [lid], options: nil).firstObject else {
                    listing.banner = Banner(text: "This album no longer exists.")
                    return listing
                }
                listing.titles[comps[1]] = c.localizedTitle ?? "Album"
                listing.entries = entries(PHAsset.fetchAssets(in: c, options: sortedOptions()))
            }
        case "types":
            if comps.count == 1 {
                for (key, name, _) in Self.subtypes {
                    let o = PHFetchOptions()
                    o.predicate = Self.subtypePredicate(key)
                    listing.entries.append(folder(key, name, PHAsset.fetchAssets(with: o).count))
                    listing.titles[key] = name
                }
            } else {
                let o = sortedOptions()
                o.predicate = Self.subtypePredicate(comps[1])
                listing.titles[comps[1]] = Self.subtypes.first { $0.0 == comps[1] }?.1 ?? comps[1]
                listing.entries = entries(PHAsset.fetchAssets(with: o))
            }
        case "all": listing.entries = entries(PHAsset.fetchAssets(with: sortedOptions()))
        case "images": listing.entries = entries(PHAsset.fetchAssets(with: .image, options: sortedOptions()))
        case "videos": listing.entries = entries(PHAsset.fetchAssets(with: .video, options: sortedOptions()))
        case "favorites":
            let o = sortedOptions()
            o.predicate = NSPredicate(format: "favorite == YES")
            listing.entries = entries(PHAsset.fetchAssets(with: o))
        default:
            listing.banner = Banner(text: "This folder doesn't exist.")
        }
        return listing
    }

    static let subtypes: [(String, String, PHAssetMediaSubtype)] = [
        ("screenshots", "Screenshots", .photoScreenshot), ("live", "Live Photos", .photoLive),
        ("portrait", "Portrait", .photoDepthEffect), ("panoramas", "Panoramas", .photoPanorama),
        ("hdr", "HDR", .photoHDR), ("slomo", "Slo-mo", .videoHighFrameRate),
        ("timelapse", "Time-lapse", .videoTimelapse), ("cinematic", "Cinematic", .videoCinematic),
        ("streamed", "Streamed videos", .videoStreamed),
    ]

    static func subtypePredicate(_ key: String) -> NSPredicate {
        let raw = subtypes.first { $0.0 == key }?.2.rawValue ?? 0
        return NSPredicate(format: "(mediaSubtypes & %d) != 0", Int(raw))
    }

    private func sortedOptions() -> PHFetchOptions {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        o.includeHiddenAssets = false
        return o
    }

    static func resourceTypeName(_ t: PHAssetResourceType) -> String {
        switch t {
        case .photo: return "Original photo"
        case .video: return "Original video"
        case .audio: return "Audio"
        case .alternatePhoto: return "Alternate photo (RAW or JPEG pair)"
        case .fullSizePhoto: return "Edited photo"
        case .fullSizeVideo: return "Edited video"
        case .adjustmentData: return "Adjustment data"
        case .adjustmentBasePhoto: return "Adjustment base photo"
        case .pairedVideo: return "Live Photo video"
        case .fullSizePairedVideo: return "Edited Live Photo video"
        case .adjustmentBasePairedVideo: return "Live Photo base video"
        case .adjustmentBaseVideo: return "Adjustment base video"
        case .photoProxy: return "Photo proxy"
        @unknown default: return "Resource"
        }
    }

    func entries(_ assets: PHFetchResult<PHAsset>) -> [Entry] {
        var out: [Entry] = []
        out.reserveCapacity(assets.count)
        let cache = PhotoResourceCache.shared
        assets.enumerateObjects { asset, _, _ in
            // cached per asset: a live lookup costs several ms each, minutes on a large library
            let resources = cache.resources(for: asset)
            var details = PhotosProvider.details(asset)
            details.append(Detail("Resources", resources.map { "\($0.name) (\(PhotosProvider.resourceTypeName($0.kind)))" }.joined(separator: "\n")))
            for (i, r) in resources.enumerated() {
                let primary = i == 0
                var d = details
                d.insert(Detail("Resource", PhotosProvider.resourceTypeName(r.kind)), at: 0)
                d.insert(Detail("Uniform type", r.uti), at: 1)
                out.append(Entry(
                    id: asset.localIdentifier + "#\(i)", name: r.name, isFolder: false,
                    size: r.size,
                    modified: asset.modificationDate ?? asset.creationDate, created: asset.creationDate,
                    target: .virtual("photos|\(asset.localIdentifier)|\(i)"),
                    note: primary ? nil : PhotosProvider.resourceTypeName(r.kind),
                    isHidden: false, thumbnailKey: asset.localIdentifier, details: d))
            }
        }
        cache.saveIfDirty()
        return out
    }

    static func details(_ a: PHAsset) -> [Detail] {
        var d: [Detail] = [
            Detail("Media type", a.mediaType == .video ? "Video" : (a.mediaType == .image ? "Photo" : "Other")),
            Detail("Dimensions", "\(a.pixelWidth) x \(a.pixelHeight)"),
            Detail("Local identifier", a.localIdentifier),
            Detail("Favorite", a.isFavorite ? "Yes" : "No"),
        ]
        if a.duration > 0 { d.append(Detail("Duration", String(format: "%.1f s", a.duration))) }
        if let l = a.location {
            d.append(Detail("Location", String(format: "%.6f, %.6f", l.coordinate.latitude, l.coordinate.longitude)))
            d.append(Detail("Altitude", String(format: "%.1f m", l.altitude)))
        }
        var subtypes: [String] = []
        let s = a.mediaSubtypes
        if s.contains(.photoLive) { subtypes.append("Live Photo") }
        if s.contains(.photoHDR) { subtypes.append("HDR") }
        if s.contains(.photoPanorama) { subtypes.append("Panorama") }
        if s.contains(.photoScreenshot) { subtypes.append("Screenshot") }
        if s.contains(.photoDepthEffect) { subtypes.append("Portrait") }
        if s.contains(.videoHighFrameRate) { subtypes.append("Slo-mo") }
        if s.contains(.videoTimelapse) { subtypes.append("Time-lapse") }
        if s.contains(.videoCinematic) { subtypes.append("Cinematic") }
        if !subtypes.isEmpty { d.append(Detail("Subtypes", subtypes.joined(separator: ", "))) }
        if a.representsBurst { d.append(Detail("Burst", a.burstIdentifier ?? "Yes")) }
        if a.hasAdjustments { d.append(Detail("Edited", "Yes")) }
        d.append(Detail("Hidden", a.isHidden ? "Yes" : "No"))
        return d
    }

    func materialize(_ key: String) async throws -> URL {
        if key == "meta" { return try metadataExport() }
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let index = Int(parts[1]),
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [parts[0]], options: nil).firstObject else {
            throw ProviderError(message: "This photo is no longer in the library.")
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard index < resources.count else { throw ProviderError(message: "This resource is no longer available.") }
        let r = resources[index]
        let url = Exports.folder().appendingPathComponent(Exports.safe(r.originalFilename))
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        try await PHAssetResourceManager.default().writeData(for: r, toFile: url, options: opts)
        return url
    }

    private func metadataData() throws -> Data {
        var rows: [[String: Any]] = []
        let iso = ISO8601DateFormatter()
        PHAsset.fetchAssets(with: nil).enumerateObjects { a, _, _ in
            var row: [String: Any] = [:]
            for d in PhotosProvider.details(a) { row[d.label] = d.value }
            row["created"] = a.creationDate.map { iso.string(from: $0) } ?? ""
            row["modified"] = a.modificationDate.map { iso.string(from: $0) } ?? ""
            row["resources"] = PHAssetResource.assetResources(for: a).map {
                ["filename": $0.originalFilename, "type": PhotosProvider.resourceTypeName($0.type), "uti": $0.uniformTypeIdentifier]
            }
            rows.append(row)
        }
        return try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
    }

    private func metadataExport() throws -> URL {
        try Exports.write(try metadataData(), name: "Photo library metadata.json")
    }

    func leafData(_ key: String) async -> Data? {
        key == "meta" ? (try? metadataData()) : nil   // resources stream their bytes via materialize
    }

    /// Streams a resource (from iCloud if needed) into a growing leaf: up to 32 MB in memory,
    /// larger to a temp file as it arrives.
    func streamContent(_ key: String) -> TFSGrowingLeaf? {
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let index = Int(parts[1]),
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [parts[0]], options: nil).firstObject else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard index < resources.count else { return nil }
        let r = resources[index]
        let known = (r.value(forKey: "fileSize") as? NSNumber)?.int64Value ?? 0
        let leaf = TFSGrowingLeaf(declared: UInt64(max(0, known)))
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        let request = RequestBox()
        // weak: a leaf dropped with no reader cancels its download
        request.id = PHAssetResourceManager.default().requestData(for: r, options: opts, dataReceivedHandler: { [weak leaf] chunk in
            if let leaf { leaf.append(chunk) } else if let id = request.id { PHAssetResourceManager.default().cancelDataRequest(id) }
        }, completionHandler: { [weak leaf] error in
            leaf?.finish(ok: error == nil)
        })
        return leaf
    }

    func delete(_ entries: [Entry]) async throws {
        let ids = Set(entries.compactMap { e -> String? in
            if case .virtual(let k) = e.target, k.hasPrefix("photos|") {
                return k.split(separator: "|").dropFirst().first.map(String.init)
            }
            return nil
        })
        guard !ids.isEmpty else { return }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(ids), options: nil)
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets)
        }
    }

    let imageManager = PHCachingImageManager()

    @discardableResult
    func thumbnail(_ localID: String, side: CGFloat, done: @escaping (UIImage?) -> Void) -> PHImageRequestID? {
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [localID], options: nil).firstObject else {
            done(nil)
            return nil
        }
        return thumbnail(a, side: side, done: done)
    }

    @discardableResult
    func thumbnail(_ a: PHAsset, side: CGFloat, done: @escaping (UIImage?) -> Void) -> PHImageRequestID {
        let o = PHImageRequestOptions()
        o.deliveryMode = .opportunistic
        o.isNetworkAccessAllowed = true
        o.resizeMode = .fast
        let scale = UIScreen.main.scale
        return imageManager.requestImage(for: a, targetSize: CGSize(width: side * scale, height: side * scale),
                                         contentMode: .aspectFill, options: o) { img, _ in done(img) }
    }
}

/// Per-asset resource facts cached by identifier and modification date, persisted. A live
/// lookup costs several ms per asset, so the library is warmed once in the background.
final class PhotoResourceCache: @unchecked Sendable {
    struct Res: Codable {
        let name: String
        let size: Int64?
        let type: Int
        let uti: String
        var kind: PHAssetResourceType { PHAssetResourceType(rawValue: type) ?? .photo }
    }
    private struct Item: Codable {
        let mod: Double
        let res: [Res]
    }

    static let shared = PhotoResourceCache()

    private let lock = NSLock()
    private var map: [String: Item] = [:]
    private var unsaved = 0
    private var warming = false
    private let file: URL

    private init() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        file = dir.appendingPathComponent("photo-resources.plist")
        if let d = try? Data(contentsOf: file),
           let m = try? PropertyListDecoder().decode([String: Item].self, from: d) {
            // drop entries from older builds that kept zero sizes
            map = m.filter { $0.value.res.allSatisfy { ($0.size ?? 0) > 0 } }
        }
    }

    private static func modKey(_ a: PHAsset) -> Double {
        (a.modificationDate ?? a.creationDate)?.timeIntervalSinceReferenceDate ?? 0
    }

    /// In assetResources(for:) order, which a read's resource index refers to.
    func resources(for a: PHAsset) -> [Res] {
        let id = a.localIdentifier
        let mod = Self.modKey(a)
        lock.lock()
        if let hit = map[id], hit.mod == mod {
            lock.unlock()
            return hit.res
        }
        lock.unlock()
        let res = PHAssetResource.assetResources(for: a).map {
            Res(name: $0.originalFilename, size: ($0.value(forKey: "fileSize") as? NSNumber)?.int64Value,
                type: $0.type.rawValue, uti: $0.uniformTypeIdentifier)
        }
        // unknown size (iCloud-only original, shared album): measure it, first, since someone is looking
        guard res.allSatisfy({ ($0.size ?? 0) > 0 }) else {
            if let measured = measuredSizes(id, mod: mod, count: res.count) {
                return zip(res, measured).map { Res(name: $0.name, size: $1, type: $0.type, uti: $0.uti) }
            }
            enqueueSizeProbe(id, front: true)
            return res
        }
        lock.lock()
        map[id] = Item(mod: mod, res: res)
        unsaved += 1
        let flush = unsaved >= 500
        lock.unlock()
        if flush { save() }
        return res
    }

    func saveIfDirty() {
        lock.lock()
        let dirty = unsaved > 0
        lock.unlock()
        if dirty { save() }
    }

    func save() {
        lock.lock()
        let snapshot = map
        unsaved = 0
        lock.unlock()
        if let d = try? PropertyListEncoder().encode(snapshot) {
            try? d.write(to: file, options: .atomic)
        }
    }


    // sizes measured by streaming, keyed by asset id, valid for that modification date
    private struct Measured: Codable {
        let mod: Double
        let sizes: [Int64]
    }
    private var measured: [String: Measured] = [:]
    private var urgentQueue: [String] = []
    private var backgroundQueue: [String] = []
    private var queued = Set<String>()
    private var probing = false
    private var unmetered = false
    private lazy var measuredFile: URL = file.deletingLastPathComponent().appendingPathComponent("photo-sizes.plist")
    private var pathMonitor: NWPathMonitor?

    private func measuredSizes(_ id: String, mod: Double, count: Int) -> [Int64]? {
        lock.lock(); defer { lock.unlock() }
        loadMeasuredLocked()
        guard let m = measured[id], m.mod == mod, m.sizes.count == count else { return nil }
        return m.sizes
    }

    private var measuredLoaded = false
    private func loadMeasuredLocked() {
        guard !measuredLoaded else { return }
        measuredLoaded = true
        if let d = try? Data(contentsOf: measuredFile),
           let m = try? PropertyListDecoder().decode([String: Measured].self, from: d) {
            measured = m
        }
    }

    /// `front`: someone is looking, so measured next over any network; otherwise waits for Wi-Fi.
    func enqueueSizeProbe(_ id: String, front: Bool) {
        lock.lock()
        if queued.contains(id) {
            if front, let i = backgroundQueue.firstIndex(of: id) {
                backgroundQueue.remove(at: i)
                urgentQueue.append(id)
            }
        } else {
            queued.insert(id)
            if front { urgentQueue.append(id) } else { backgroundQueue.append(id) }
        }
        let start = !probing
        probing = true
        lock.unlock()
        if pathMonitor == nil { startNetworkWatch() }
        if start { Task.detached(priority: .utility) { [self] in await self.runSizeProbe() } }
    }

    private func startNetworkWatch() {
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            self.lock.lock()
            let was = self.unmetered
            self.unmetered = path.status == .satisfied && !path.isExpensive
            let resume = !was && self.unmetered && !self.probing && !(self.urgentQueue.isEmpty && self.backgroundQueue.isEmpty)
            if resume { self.probing = true }
            self.lock.unlock()
            if resume { Task.detached(priority: .utility) { [self] in await self.runSizeProbe() } }
        }
        m.start(queue: DispatchQueue.global(qos: .utility))
        pathMonitor = m
    }

    /// Streams originals from iCloud, so only on an unmetered network; looked-at folders first.
    private func nextProbe() -> String? {
        lock.lock(); defer { lock.unlock() }
        if unmetered {
            if !urgentQueue.isEmpty { return urgentQueue.removeFirst() }
            if !backgroundQueue.isEmpty { return backgroundQueue.removeFirst() }
        }
        probing = false
        return nil
    }

    private func runSizeProbe() async {
        var sinceSave = 0
        // let the network monitor report before deciding the link is metered
        try? await Task.sleep(for: .seconds(1))
        while let id = nextProbe() {
            // wait while the PC is transferring
            while TFSActivity.shared.transferring(within: 1.0) {
                try? await Task.sleep(for: .milliseconds(500))
            }
            if let a = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject {
                let resources = PHAssetResource.assetResources(for: a)
                var sizes: [Int64] = []
                for r in resources {
                    if let known = (r.value(forKey: "fileSize") as? NSNumber)?.int64Value, known > 0 {
                        sizes.append(known)
                    } else {
                        sizes.append(await Self.streamedSize(r))
                    }
                }
                if sizes.allSatisfy({ $0 > 0 }) {
                    lock.lock()
                    loadMeasuredLocked()
                    measured[id] = Measured(mod: Self.modKey(a), sizes: sizes)
                    lock.unlock()
                    sinceSave += 1
                }
            }
            lock.lock(); queued.remove(id); lock.unlock()
            if sinceSave >= 25 { saveMeasured(); sinceSave = 0 }
        }
        saveMeasured()
    }

    private static func streamedSize(_ r: PHAssetResource) async -> Int64 {
        await withCheckedContinuation { (done: CheckedContinuation<Int64, Never>) in
            let opts = PHAssetResourceRequestOptions()
            opts.isNetworkAccessAllowed = true
            let counter = ByteCounter()
            PHAssetResourceManager.default().requestData(for: r, options: opts, dataReceivedHandler: { chunk in
                counter.add(Int64(chunk.count))
            }, completionHandler: { error in
                done.resume(returning: error == nil ? counter.total : 0)
            })
        }
    }

    private func saveMeasured() {
        lock.lock(); let snapshot = measured; lock.unlock()
        if let d = try? PropertyListEncoder().encode(snapshot) {
            try? d.write(to: measuredFile, options: .atomic)
        }
    }

    func warmInBackground() {
        lock.lock()
        if warming {
            lock.unlock()
            return
        }
        warming = true
        lock.unlock()
        Task.detached(priority: .utility) { [self] in
            var seen = Set<String>()
            let all = PHFetchOptions()
            all.includeHiddenAssets = true
            PHAsset.fetchAssets(with: all).enumerateObjects { a, _, _ in
                seen.insert(a.localIdentifier)
                let res = self.resources(for: a)
                if !res.allSatisfy({ ($0.size ?? 0) > 0 }) {
                    self.enqueueSizeProbe(a.localIdentifier, front: false) // background, Wi-Fi only
                }
            }
            self.lock.lock()
            self.map = self.map.filter { seen.contains($0.key) }
            self.warming = false
            self.unsaved += 1
            self.lock.unlock()
            self.save()
        }
    }
}

private final class ByteCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    func add(_ n: Int64) { lock.lock(); value += n; lock.unlock() }
    var total: Int64 { lock.lock(); defer { lock.unlock() }; return value }
}

/// Set after requestData returns, so its own data handler can cancel it.
private final class RequestBox: @unchecked Sendable {
    var id: PHAssetResourceDataRequestID?
}
