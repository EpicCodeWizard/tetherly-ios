import Foundation
import Photos

/// PhotoKit queries for the PC: albums, date-sorted pages, and change notices. Fetch results are
/// lazy (PhotoKit loads rows as they are read), so a page never touches the rest of the library.
/// Everything runs on `queue`.
final class Library: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = Library()

    let queue = DispatchQueue(label: "com.tetherly.dev.photos.library", qos: .userInitiated)
    /// Called on `queue` with a `changed` message for the PC.
    var onChange: (([String: Any]) -> Void)?

    /// album id ("" is the whole library) to its date-sorted fetch, kept so paging is stable
    private var fetches: [String: PHFetchResult<PHAsset>] = [:]
    private var userAlbums: PHFetchResult<PHAssetCollection>?
    private var observing = false

    static var authorized: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    static var accessText: String {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: return "full"
        case .limited: return "limited"
        case .notDetermined: return "not_determined"
        default: return "denied"
        }
    }

    // MARK: on queue

    func observe() {
        guard !observing, Library.authorized else { return }
        observing = true
        PHPhotoLibrary.shared().register(self)
        _ = fetch("")
        userAlbums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
    }

    private static func sorted() -> PHFetchOptions {
        let o = PHFetchOptions()
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return o
    }

    private func collection(_ id: String) -> PHAssetCollection? {
        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
    }

    func fetch(_ album: String) -> PHFetchResult<PHAsset>? {
        if let f = fetches[album] { return f }
        let f: PHFetchResult<PHAsset>
        if album.isEmpty {
            f = PHAsset.fetchAssets(with: Library.sorted())
        } else {
            guard let c = collection(album) else { return nil }
            f = PHAsset.fetchAssets(in: c, options: Library.sorted())
        }
        fetches[album] = f
        return f
    }

    func albums() -> [[String: Any]] {
        var lib: [String: Any] = ["id": "", "title": "Library", "kind": "library", "count": fetch("")?.count ?? 0]
        if let a = fetch("")?.firstObject { lib["cover"] = Library.ref(a) }
        var out: [[String: Any]] = [lib]
        let smart: [PHAssetCollectionSubtype] = [
            .smartAlbumFavorites, .smartAlbumVideos, .smartAlbumLivePhotos, .smartAlbumSelfPortraits,
            .smartAlbumScreenshots, .smartAlbumPanoramas, .smartAlbumRAW,
        ]
        for sub in smart {
            PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: sub, options: nil).enumerateObjects { c, _, _ in
                let n = PHAsset.fetchAssets(in: c, options: nil).count
                if n > 0 { out.append(Library.album(c, "smart", n)) }
            }
        }
        let user = userAlbums ?? PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        user.enumerateObjects { c, _, _ in
            // estimatedAssetCount is NSNotFound for many albums; a count fetch is cheap
            let n = c.estimatedAssetCount != NSNotFound ? c.estimatedAssetCount : PHAsset.fetchAssets(in: c, options: nil).count
            let kind = c.assetCollectionSubtype == .albumCloudShared ? "shared" : "user"
            out.append(Library.album(c, kind, n))
        }
        return out
    }

    private static func album(_ c: PHAssetCollection, _ kind: String, _ n: Int) -> [String: Any] {
        var o: [String: Any] = ["id": c.localIdentifier, "title": c.localizedTitle ?? "", "kind": kind, "count": n]
        // the newest item is the album's key photo on the PC
        if n > 0 {
            let opts = Library.sorted()
            opts.fetchLimit = 1
            if let a = PHAsset.fetchAssets(in: c, options: opts).firstObject { o["cover"] = ref(a) }
        }
        return o
    }

    static func ref(_ a: PHAsset) -> [String: Any] {
        ["id": a.localIdentifier, "modified": ms(a.modificationDate)]
    }

    /// One page of `album`, newest first.
    func list(album: String, offset: Int, limit: Int) -> [String: Any]? {
        guard let f = fetch(album) else { return nil }
        let total = f.count
        let lo = max(0, min(offset, total))
        let hi = min(total, lo + max(0, min(limit, 2000)))
        var items: [[String: Any]] = []
        items.reserveCapacity(hi - lo)
        if hi > lo {
            f.enumerateObjects(at: IndexSet(integersIn: lo..<hi), options: []) { a, _, _ in items.append(Library.item(a)) }
        }
        return ["total": total, "offset": lo, "items": items]
    }

    static func kind(_ a: PHAsset) -> String {
        if a.mediaType == .video { return "video" }
        return a.mediaSubtypes.contains(.photoLive) ? "live" : "photo"
    }

    static func ms(_ d: Date?) -> Any {
        guard let d else { return NSNull() }
        return Int64(d.timeIntervalSince1970 * 1000)
    }

    static func item(_ a: PHAsset) -> [String: Any] {
        var o: [String: Any] = [
            "id": a.localIdentifier, "kind": kind(a),
            "created": ms(a.creationDate), "modified": ms(a.modificationDate),
            "w": a.pixelWidth, "h": a.pixelHeight, "fav": a.isFavorite,
        ]
        if a.mediaType == .video { o["dur"] = a.duration }
        return o
    }

    // MARK: changes

    func photoLibraryDidChange(_ change: PHChange) {
        queue.async { self.apply(change) }
    }

    private func apply(_ change: PHChange) {
        var msg: [String: Any] = ["t": "changed"]
        var touched: [String] = []
        for (album, f) in fetches {
            guard let d = change.changeDetails(for: f) else { continue }
            fetches[album] = d.fetchResultAfterChanges
            touched.append(album)
            guard album.isEmpty else { continue }
            if !d.hasIncrementalChanges {
                msg["reset"] = true
            } else {
                let ins = d.insertedObjects.map(\.localIdentifier)
                let rem = d.removedObjects.map(\.localIdentifier)
                let chg = d.changedObjects.map(\.localIdentifier)
                // a big batch (an import, iCloud sync) is cheaper to re-list than to describe
                if ins.count + rem.count + chg.count > 500 {
                    msg["reset"] = true
                } else {
                    msg["inserted"] = ins; msg["removed"] = rem; msg["changed"] = chg
                }
            }
        }
        if let u = userAlbums, let d = change.changeDetails(for: u) {
            userAlbums = d.fetchResultAfterChanges
            msg["album_list"] = true
        }
        guard !touched.isEmpty || msg["album_list"] != nil else { return }
        msg["albums"] = touched
        onChange?(msg)
    }

    /// Access was granted later: start over with fresh fetches.
    func reset() {
        fetches = [:]
        userAlbums = nil
        if observing {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
            observing = false
        }
        observe()
    }
}
