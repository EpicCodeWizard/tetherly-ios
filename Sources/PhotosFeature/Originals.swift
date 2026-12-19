import AVFoundation
import Foundation
import ImageIO
import Photos
import PhotosWire
import UniformTypeIdentifiers

/// The original files of an asset, as stored: the photo (HEIC, JPEG or RAW), the RAW of a
/// RAW+JPEG pair, the video, and a Live Photo's video. Streamed through PHAssetResourceManager.
enum Originals {
    struct Part {
        let resource: PHAssetResource
        let name: String
        let size: Int64?
        var isHEIF: Bool {
            guard let t = UTType(resource.uniformTypeIdentifier) else { return false }
            return t.conforms(to: .heic) || t.conforms(to: .heif)
        }

        var isVideo: Bool { [.video, .fullSizeVideo, .pairedVideo, .fullSizePairedVideo].contains(resource.type) }

        /// The name it is sent under: HEIC as JPEG with `jpeg`, video as H.264 MP4 with `h264`.
        func sentName(jpeg: Bool, h264: Bool) -> String {
            if jpeg && isHEIF { return Originals.jpegName(name) }
            if h264 && isVideo { return Originals.mp4Name(name) }
            return name
        }

        func describe(_ i: Int, jpeg: Bool, h264: Bool = false) -> [String: Any] {
            let converted = (jpeg && isHEIF) || (h264 && isVideo)
            // a converted file's size is known only once it is made
            var known: Any = NSNull()
            if !converted, let size { known = size }
            return ["part": i, "name": sentName(jpeg: jpeg, h264: h264), "uti": resource.uniformTypeIdentifier,
                    "role": Originals.role(resource.type), "size": known,
                    "converted": converted]
        }
    }

    static func role(_ t: PHAssetResourceType) -> String {
        switch t {
        case .photo, .fullSizePhoto: return "photo"
        case .alternatePhoto: return "alt_photo"
        case .pairedVideo, .fullSizePairedVideo: return "paired_video"
        case .video, .fullSizeVideo: return "video"
        default: return "other"
        }
    }

    static func parts(_ a: PHAsset, edited: Bool, live: Bool) -> [Part] {
        let rs = PHAssetResource.assetResources(for: a)
        func first(_ t: PHAssetResourceType) -> PHAssetResource? { rs.first { $0.type == t } }
        var picked: [PHAssetResource?] = []
        if a.mediaType == .video {
            picked.append(edited ? (first(.fullSizeVideo) ?? first(.video)) : first(.video))
        } else {
            picked.append(edited ? (first(.fullSizePhoto) ?? first(.photo)) : first(.photo))
            if !edited { picked.append(first(.alternatePhoto)) }
            if live && a.mediaSubtypes.contains(.photoLive) {
                picked.append(edited ? (first(.fullSizePairedVideo) ?? first(.pairedVideo)) : first(.pairedVideo))
            }
        }
        var list = picked.compactMap { $0 }
        if list.isEmpty, let any = rs.first { list = [any] }
        // edits are named FullSizeRender.*: keep the original's stem so files stay together
        let stem = ((first(.photo) ?? first(.video) ?? list.first)?.originalFilename as NSString?)?.deletingPathExtension ?? "IMG"
        return list.map { r in
            var name = r.originalFilename
            if [.fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo].contains(r.type) {
                name = stem + "." + (name as NSString).pathExtension
            }
            return Part(resource: r, name: name, size: (r.value(forKey: "fileSize") as? NSNumber)?.int64Value)
        }
    }

    static func jpegName(_ name: String) -> String { (name as NSString).deletingPathExtension + ".JPG" }

    static func mp4Name(_ name: String) -> String { (name as NSString).deletingPathExtension + ".MP4" }

    // MARK: H.264 exports

    /// Exports are kept here by asset id, modification date and part, so an interrupted transfer
    /// resumes from the same bytes and a repeat request sends at once.
    static let exportFolder: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PhotosH264", isDirectory: true)
    }()

    /// Unused exports are deleted after this long.
    static let exportMaxAge: TimeInterval = 3 * 24 * 3600

    private static func exportStem(_ a: PHAsset) -> String {
        let id = a.localIdentifier.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" }
        return String(id)
    }

    /// The part as H.264 MP4 (AVAssetExportPresetHighestQuality), from the cache or made now.
    /// A video asset exports through PHImageManager; a Live Photo's video through its resource.
    static func h264(_ a: PHAsset, _ p: Part, cancelled: @escaping () -> Bool,
                     progress: @escaping (Double) -> Void) async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: exportFolder, withIntermediateDirectories: true)
        let modified = Int64((a.modificationDate ?? a.creationDate ?? Date(timeIntervalSince1970: 0)).timeIntervalSince1970 * 1000)
        let stem = exportStem(a)
        let name = "\(stem)-\(modified)-\(p.resource.type.rawValue).mp4"
        let url = exportFolder.appendingPathComponent(name)
        pruneExports(asset: stem, current: "\(stem)-\(modified)-")
        if fm.fileExists(atPath: url.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
            return url
        }
        let tmp = exportFolder.appendingPathComponent("\(UUID().uuidString).tmp.mp4")
        var source: URL?
        defer {
            try? fm.removeItem(at: tmp)
            if let source { try? fm.removeItem(at: source) }
        }
        let session: AVAssetExportSession
        if a.mediaType == .video {
            session = try await videoExportSession(a, current: p.resource.type == .fullSizeVideo, progress: progress)
        } else {
            let file = exportFolder.appendingPathComponent("\(UUID().uuidString).src.\((p.name as NSString).pathExtension)")
            source = file
            try await writeResource(p.resource, to: file, progress: progress)
            guard let s = AVAssetExportSession(asset: AVURLAsset(url: file), presetName: AVAssetExportPresetHighestQuality) else {
                throw ExportError("this video cannot be exported as H.264")
            }
            session = s
        }
        if cancelled() { throw CancellationError() }
        session.outputURL = tmp
        session.outputFileType = .mp4
        try await run(session, cancelled: cancelled)
        if fm.fileExists(atPath: url.path) { try? fm.removeItem(at: url) }
        try fm.moveItem(at: tmp, to: url)
        return url
    }

    struct ExportError: LocalizedError {
        let errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    private static func videoExportSession(_ a: PHAsset, current: Bool, progress: @escaping (Double) -> Void) async throws -> AVAssetExportSession {
        let o = PHVideoRequestOptions()
        o.isNetworkAccessAllowed = true
        o.version = current ? .current : .original
        o.deliveryMode = .highQualityFormat
        o.progressHandler = { f, _, _, _ in progress(f) }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<AVAssetExportSession, Error>) in
            PHImageManager.default().requestExportSession(forVideo: a, options: o, exportPreset: AVAssetExportPresetHighestQuality) { s, info in
                if let s {
                    c.resume(returning: s)
                } else {
                    let e = info?[PHImageErrorKey] as? Error ?? ExportError("this video cannot be exported as H.264")
                    c.resume(throwing: e)
                }
            }
        }
    }

    private static func writeResource(_ r: PHAssetResource, to url: URL, progress: @escaping (Double) -> Void) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: r, toFile: url, options: options(progress)) { err in
                if let err { c.resume(throwing: err) } else { c.resume() }
            }
        }
    }

    /// One export; a PC cancel stops it (checked every quarter second while it runs).
    private static func run(_ s: AVAssetExportSession, cancelled: @escaping () -> Bool) async throws {
        let box = ExportBox(s)
        let watch = Task.detached {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if cancelled() { box.session.cancelExport(); return }
            }
        }
        defer { watch.cancel() }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            box.session.exportAsynchronously {
                switch box.session.status {
                case .completed: c.resume()
                case .cancelled: c.resume(throwing: CancellationError())
                default: c.resume(throwing: box.session.error ?? ExportError("the H.264 export failed"))
                }
            }
        }
    }

    /// Exports of an earlier version of this asset, abandoned temp files, and anything unused for
    /// `exportMaxAge` are deleted; this version's exports stay.
    static func pruneExports(asset: String, current: String) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: exportFolder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let now = Date()
        for f in files {
            let n = f.lastPathComponent
            let modified = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? now
            let old = now.timeIntervalSince(modified) > exportMaxAge
            // a temp file younger than an hour may belong to an export running on another channel
            let staleTemp = (n.contains(".tmp.") || n.contains(".src.")) && now.timeIntervalSince(modified) > 3600
            let replaced = n.hasPrefix(asset + "-") && !n.hasPrefix(current)
            let unused = old && !n.hasPrefix(current)
            if unused || staleTemp || replaced { try? fm.removeItem(at: f) }
        }
    }

    private static func options(_ progress: @escaping (Double) -> Void) -> PHAssetResourceRequestOptions {
        let o = PHAssetResourceRequestOptions()
        // iCloud-only originals download first; the handler reports how far
        o.isNetworkAccessAllowed = true
        o.progressHandler = { progress($0) }
        return o
    }

    /// Streams the resource from `offset` as data frames, at the pace the link takes them.
    /// Returns the resource's full size.
    static func stream(_ r: PHAssetResource, from offset: Int64, session: Session, rid: Int,
                       progress: @escaping (Double) -> Void) async throws -> Int64 {
        let pipe = ChunkPipe()
        let mgr = PHAssetResourceManager.default()
        let req = mgr.requestData(for: r, options: options(progress), dataReceivedHandler: { pipe.push($0) },
                                  completionHandler: { pipe.finish($0) })
        var seen: Int64 = 0
        let size = session.chunkSize
        do {
            while let d = try await pipe.next() {
                if session.isCancelled(rid) { throw CancellationError() }
                let start = seen
                seen += Int64(d.count)
                // resuming: the bytes before `offset` are already on the PC
                guard seen > offset else { continue }
                var at = Int(max(0, offset - start))
                while at < d.count {
                    let end = min(d.count, at + size)
                    try await session.send(PhotosWire.frame(PhotosWire.data, d.subdata(in: at..<end)))
                    at = end
                }
            }
        } catch {
            mgr.cancelDataRequest(req)
            pipe.cancel()
            throw error
        }
        return seen
    }

    /// A photo in memory, for conversion (photos only, never videos).
    static func wholeData(_ r: PHAssetResource, progress: @escaping (Double) -> Void) async throws -> Data {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            let acc = DataBox()
            PHAssetResourceManager.default().requestData(for: r, options: options(progress), dataReceivedHandler: { acc.append($0) },
                                                         completionHandler: { err in
                if let err { c.resume(throwing: err) } else { c.resume(returning: acc.take()) }
            })
        }
    }

    /// HEIC to JPEG with ImageIO (the phone's HEVC decoder), keeping EXIF, GPS and the colour profile.
    static func toJPEG(_ d: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(dst, src, 0, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }
}

/// AVAssetExportSession is not Sendable; it is only touched through this box.
private final class ExportBox: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ s: AVAssetExportSession) { session = s }
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var d = Data()
    func append(_ x: Data) { lock.lock(); d.append(x); lock.unlock() }
    func take() -> Data { lock.lock(); defer { lock.unlock() }; return d }
}

/// PhotoKit pushes data as fast as it reads, with no way to pause it. Blocking its handler
/// while more than `limit` bytes wait is the back pressure: a video never sits in memory whole.
final class ChunkPipe: @unchecked Sendable {
    private let limit = 8 << 20
    private let lock = NSLock()
    private let space = DispatchSemaphore(value: 0)
    private var chunks: [Data] = []
    private var bytes = 0
    private var blocked = false
    private var done = false
    private var cancelled = false
    private var failure: Error?
    private var waiter: CheckedContinuation<Data?, Error>?

    /// PhotoKit's queue.
    func push(_ d: Data) {
        lock.lock()
        if cancelled { lock.unlock(); return }
        if let w = waiter {
            waiter = nil
            lock.unlock()
            w.resume(returning: d)
            return
        }
        chunks.append(d)
        bytes += d.count
        let full = bytes > limit
        if full { blocked = true }
        lock.unlock()
        if full { space.wait() }
    }

    func finish(_ e: Error?) {
        lock.lock()
        done = true
        failure = e
        let w = waiter
        waiter = nil
        lock.unlock()
        if let w { if let e { w.resume(throwing: e) } else { w.resume(returning: nil) } }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        chunks = []
        bytes = 0
        let b = blocked
        blocked = false
        lock.unlock()
        if b { space.signal() }
    }

    func next() async throws -> Data? {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data?, Error>) in
            lock.lock()
            if !chunks.isEmpty {
                let d = chunks.removeFirst()
                bytes -= d.count
                let wake = blocked && bytes <= limit
                if wake { blocked = false }
                lock.unlock()
                if wake { space.signal() }
                c.resume(returning: d)
            } else if done {
                let e = failure
                lock.unlock()
                if let e { c.resume(throwing: e) } else { c.resume(returning: nil) }
            } else {
                waiter = c
                lock.unlock()
            }
        }
    }
}
