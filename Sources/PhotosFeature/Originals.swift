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

        func describe(_ i: Int, jpeg: Bool) -> [String: Any] {
            let converted = jpeg && isHEIF
            // a converted JPEG's size is known only once it is made
            var known: Any = NSNull()
            if !converted, let size { known = size }
            return ["part": i, "name": converted ? Originals.jpegName(name) : name, "uti": resource.uniformTypeIdentifier,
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
