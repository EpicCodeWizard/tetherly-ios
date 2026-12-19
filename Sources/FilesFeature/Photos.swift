import Foundation
import Network
import Photos
import UIKit
import TetherCore
import L10n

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
    var title: String { L("files.libraries.photos.title") }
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
        case .limited: return Banner(text: L("files.libraries.photos.limited"), action: .limitedPhotos)
        case .notDetermined: return Banner(text: L("files.libraries.photos.needsPermission"), action: .request(id))
        default: return Banner(text: L("files.libraries.photos.accessOff"), action: .openSettings)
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
                folder("all", L("files.libraries.photos.all"), PHAsset.fetchAssets(with: nil).count),
                folder("images", L("files.libraries.photos.images"), images),
                folder("videos", L("files.libraries.photos.videos"), videos),
                folder("favorites", L("files.libraries.photos.favorites"), PHAsset.fetchAssets(with: opts).count),
                folder("albums", L("files.libraries.photos.albums"), nil),
                folder("types", L("files.libraries.photos.mediaTypes"), nil),
                folder("smart", L("files.libraries.photos.smartAlbums"), nil),
                Entry(id: "meta", name: L("files.libraries.photos.metadataFileName"), isFolder: false, target: .virtual("photos|meta")),
            ]
            listing.titles = ["all": L("files.libraries.photos.all"), "images": L("files.libraries.photos.images"), "videos": L("files.libraries.photos.videos"),
                              "favorites": L("files.libraries.photos.favorites"), "albums": L("files.libraries.photos.albums"), "smart": L("files.libraries.photos.smartAlbums"), "types": L("files.libraries.photos.mediaTypes")]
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
                    let name = c.localizedTitle ?? L("files.libraries.photos.untitledAlbum")
                    out.append(Entry(id: cid, name: name, isFolder: true, modified: c.endDate, created: c.startDate,
                                     target: .address(.library(self.id, comps + [cid])), note: count.map { ByteFormat.items($0) }))
                    listing.titles[cid] = name
                }
                listing.entries = out
            } else {
                let lid = Address.unescape(comps[1])
                guard let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [lid], options: nil).firstObject else {
                    listing.banner = Banner(text: L("files.libraries.photos.albumGone"))
                    return listing
                }
                listing.titles[comps[1]] = c.localizedTitle ?? L("files.libraries.photos.album")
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
            listing.banner = Banner(text: L("files.libraries.photos.folderMissing"))
        }
        return listing
    }

    static let subtypes: [(String, String, PHAssetMediaSubtype)] = [
        ("screenshots", L("files.libraries.photos.types.screenshots"), .photoScreenshot), ("live", L("files.libraries.photos.types.live"), .photoLive),
        ("portrait", L("files.libraries.photos.types.portrait"), .photoDepthEffect), ("panoramas", L("files.libraries.photos.types.panoramas"), .photoPanorama),
        ("hdr", L("files.libraries.photos.types.hdr"), .photoHDR), ("slomo", L("files.libraries.photos.types.slomo"), .videoHighFrameRate),
        ("timelapse", L("files.libraries.photos.types.timelapse"), .videoTimelapse), ("cinematic", L("files.libraries.photos.types.cinematic"), .videoCinematic),
        ("streamed", L("files.libraries.photos.types.streamed"), .videoStreamed),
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
        case .photo: return L("files.libraries.photos.resourceType.photo")
        case .video: return L("files.libraries.photos.resourceType.video")
        case .audio: return L("files.libraries.photos.resourceType.audio")
        case .alternatePhoto: return L("files.libraries.photos.resourceType.alternatePhoto")
        case .fullSizePhoto: return L("files.libraries.photos.resourceType.fullSizePhoto")
        case .fullSizeVideo: return L("files.libraries.photos.resourceType.fullSizeVideo")
        case .adjustmentData: return L("files.libraries.photos.resourceType.adjustmentData")
        case .adjustmentBasePhoto: return L("files.libraries.photos.resourceType.adjustmentBasePhoto")
        case .pairedVideo: return L("files.libraries.photos.resourceType.pairedVideo")
        case .fullSizePairedVideo: return L("files.libraries.photos.resourceType.fullSizePairedVideo")
        case .adjustmentBasePairedVideo: return L("files.libraries.photos.resourceType.adjustmentBasePairedVideo")
        case .adjustmentBaseVideo: return L("files.libraries.photos.resourceType.adjustmentBaseVideo")
        case .photoProxy: return L("files.libraries.photos.resourceType.photoProxy")
        @unknown default: return L("files.libraries.photos.resourceType.other")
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
            details.append(Detail(L("files.details.resources"), resources.map { "\($0.name) (\(PhotosProvider.resourceTypeName($0.kind)))" }.joined(separator: "\n")))
            for (i, r) in resources.enumerated() {
                let primary = i == 0
                var d = details
                d.insert(Detail(L("files.details.resource"), PhotosProvider.resourceTypeName(r.kind)), at: 0)
                d.insert(Detail(L("files.details.uniformType"), r.uti), at: 1)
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
            Detail(L("files.details.mediaType"), a.mediaType == .video ? L("files.libraries.photos.mediaVideo") : (a.mediaType == .image ? L("files.libraries.photos.mediaPhoto") : L("files.libraries.photos.mediaOther"))),
            Detail(L("files.details.dimensions"), L("files.libraries.photos.dimensionsValue", ["w": String(a.pixelWidth), "h": String(a.pixelHeight)])),
            Detail(L("files.details.localIdentifier"), a.localIdentifier),
            Detail(L("files.details.favorite"), a.isFavorite ? L("common.yes") : L("common.no")),
        ]
        if a.duration > 0 { d.append(Detail(L("files.details.duration"), L("files.libraries.photos.secondsValue", ["value": String(format: "%.1f", a.duration)]))) }
        if let l = a.location {
            d.append(Detail(L("files.details.location"), String(format: "%.6f, %.6f", l.coordinate.latitude, l.coordinate.longitude)))
            d.append(Detail(L("files.details.altitude"), L("files.libraries.photos.metersValue", ["value": String(format: "%.1f", l.altitude)])))
        }
        var subtypes: [String] = []
        let s = a.mediaSubtypes
        if s.contains(.photoLive) { subtypes.append(L("files.libraries.photos.subtype.livePhoto")) }
        if s.contains(.photoHDR) { subtypes.append(L("files.libraries.photos.subtype.hdr")) }
        if s.contains(.photoPanorama) { subtypes.append(L("files.libraries.photos.subtype.panorama")) }
        if s.contains(.photoScreenshot) { subtypes.append(L("files.libraries.photos.subtype.screenshot")) }
        if s.contains(.photoDepthEffect) { subtypes.append(L("files.libraries.photos.subtype.portrait")) }
        if s.contains(.videoHighFrameRate) { subtypes.append(L("files.libraries.photos.subtype.sloMo")) }
        if s.contains(.videoTimelapse) { subtypes.append(L("files.libraries.photos.subtype.timeLapse")) }
        if s.contains(.videoCinematic) { subtypes.append(L("files.libraries.photos.subtype.cinematic")) }
        if !subtypes.isEmpty { d.append(Detail(L("files.details.subtypes"), subtypes.joined(separator: ", "))) }
        if a.representsBurst { d.append(Detail(L("files.details.burst"), a.burstIdentifier ?? L("common.yes"))) }
        if a.hasAdjustments { d.append(Detail(L("files.details.edited"), L("common.yes"))) }
        d.append(Detail(L("files.details.hidden"), a.isHidden ? L("common.yes") : L("common.no")))
        return d
    }

    func materialize(_ key: String) async throws -> URL {
        if key == "meta" { return try metadataExport() }
        let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2, let index = Int(parts[1]),
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [parts[0]], options: nil).firstObject else {
            throw ProviderError(message: L("files.libraries.photos.photoGone"))
        }
        let resources = PHAssetResource.assetResources(for: asset)
        guard index < resources.count else { throw ProviderError(message: L("files.libraries.photos.resourceGone")) }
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
        try Exports.write(try metadataData(), name: L("files.libraries.photos.metadataFileName"))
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
