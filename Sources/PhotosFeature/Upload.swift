import Foundation
import Photos

/// One upload from the PC: its files stream to a temp folder (never memory), then one
/// PHAssetCreationRequest moves them into the library. Photo plus paired video makes a Live Photo.
final class Upload: @unchecked Sendable {
    struct File {
        let name: String
        let size: Int64
        let type: PHAssetResourceType
        let url: URL
    }

    let rid: Int
    private let dir: URL?
    private var files: [File] = []
    private var index = 0
    private var left: Int64 = 0
    private var handle: FileHandle?
    private let album: String?
    private let created: Date?
    var failed = false
    /// counts and drops the bytes of a refused upload
    let isSink: Bool

    struct Bad: LocalizedError {
        let errorDescription: String?
    }

    init(rid: Int, _ m: [String: Any]) throws {
        self.rid = rid
        isSink = false
        album = (m["album"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        created = (m["created"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let list = (m["files"] as? [[String: Any]]) ?? []
        guard !list.isEmpty else { throw Bad(errorDescription: "no files") }
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("photos-upload-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dir = d
        for (i, f) in list.enumerated() {
            let raw = (f["name"] as? String) ?? "file\(i)"
            // a name only, never a path from the PC
            let name = (raw as NSString).lastPathComponent.isEmpty ? "file\(i)" : (raw as NSString).lastPathComponent
            let type: PHAssetResourceType
            switch f["role"] as? String {
            case "video": type = .video
            case "paired_video": type = .pairedVideo
            default: type = .photo
            }
            files.append(File(name: name, size: (f["size"] as? NSNumber)?.int64Value ?? 0, type: type,
                              url: d.appendingPathComponent("\(i)-\(name)")))
        }
        try open()
    }

    private init(sink n: Int64) {
        rid = 0; dir = nil; album = nil; created = nil; isSink = true
        left = n
        index = 0
    }

    static func sink(_ n: Int64) -> Upload { Upload(sink: n) }

    var complete: Bool { isSink ? left <= 0 : index >= files.count }

    /// Opens the next file, skipping empty ones.
    private func open() throws {
        handle = nil
        while index < files.count {
            let f = files[index]
            FileManager.default.createFile(atPath: f.url.path, contents: nil)
            if f.size > 0 {
                handle = try FileHandle(forWritingTo: f.url)
                left = f.size
                return
            }
            index += 1
        }
    }

    func write(_ d: Data) throws {
        if isSink { left -= Int64(d.count); return }
        var at = 0
        while at < d.count, let h = handle {
            let n = Int(min(Int64(d.count - at), left))
            try h.write(contentsOf: d.subdata(in: at..<(at + n)))
            at += n
            left -= Int64(n)
            if left == 0 {
                try h.close()
                index += 1
                try open()
            }
        }
    }

    /// The new asset's local identifier.
    func save() async throws -> String {
        final class Box: @unchecked Sendable { var id: String? }
        let box = Box()
        let files = self.files, album = self.album, created = self.created
        try await PHPhotoLibrary.shared().performChanges {
            let req = PHAssetCreationRequest.forAsset()
            for f in files {
                let o = PHAssetResourceCreationOptions()
                o.originalFilename = f.name
                o.shouldMoveFile = true
                req.addResource(with: f.type, fileURL: f.url, options: o)
            }
            if let created { req.creationDate = created }
            box.id = req.placeholderForCreatedAsset?.localIdentifier
            if let album, let p = req.placeholderForCreatedAsset,
               let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject {
                PHAssetCollectionChangeRequest(for: c)?.addAssets([p] as NSArray)
            }
        }
        return box.id ?? ""
    }

    func discard() {
        try? handle?.close()
        handle = nil
        if let dir { try? FileManager.default.removeItem(at: dir) }
    }
}
