import Foundation
import Photos
import PhotosWire
import UIKit

/// Thumbnails for every PC channel, a few at a time: visible ones first, the newest request first,
/// prefetch after. iCloud-only assets are fetched with network access (a thumbnail is small).
final class Thumbs: @unchecked Sendable {
    static let shared = Thumbs()

    struct Job {
        weak var session: Session?
        let id: String
        let px: Int
        let low: Bool
    }

    /// decodes run in parallel; more only queue inside PhotoKit
    private let maxRunning = 4
    private let lock = NSLock()
    private var queue = ThumbQueue<Job>()
    private var running = 0
    private let manager = PHCachingImageManager()

    func enqueue(_ session: Session, rid: Int, id: String, px: Int, prefetch: Bool) {
        let job = Job(session: session, id: id, px: ThumbSize.snap(px, low: session.low), low: session.low)
        lock.lock()
        queue.push(rid, job, tier: prefetch ? .prefetch : .visible)
        lock.unlock()
        pump()
    }

    func cancel(_ rid: Int) {
        lock.lock()
        let gone = queue.cancel(rid)
        lock.unlock()
        if let s = gone?.session { s.reply(["t": "error", "rid": rid, "msg": "cancelled", "code": "cancelled"]) }
    }

    private func pump() {
        while true {
            lock.lock()
            guard running < maxRunning, let next = queue.pop() else { lock.unlock(); return }
            // the PC's channel is gone: nobody wants it
            guard let s = next.item.session, s.alive else { lock.unlock(); continue }
            running += 1
            lock.unlock()
            render(next.rid, next.item, s)
        }
    }

    private func finished() {
        lock.lock(); running -= 1; lock.unlock()
        pump()
    }

    private func render(_ rid: Int, _ job: Job, _ s: Session) {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [job.id], options: nil).firstObject else {
            s.reply(["t": "error", "rid": rid, "msg": "no such asset", "code": "gone"])
            finished()
            return
        }
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = true
        o.isSynchronous = false
        let size = CGSize(width: job.px, height: job.px)
        manager.requestImage(for: asset, targetSize: size, contentMode: .aspectFit, options: o) { [weak self] img, info in
            // highQualityFormat calls once; encoding off PhotoKit's queue
            DispatchQueue.global(qos: .userInitiated).async {
                defer { self?.finished() }
                guard let img, let jpg = img.jpegData(compressionQuality: job.low ? 0.55 : 0.75) else {
                    let msg = (info?[PHImageErrorKey] as? Error)?.localizedDescription ?? "no image"
                    s.reply(["t": "error", "rid": rid, "msg": msg])
                    return
                }
                let w = Int(img.size.width * img.scale), h = Int(img.size.height * img.scale)
                s.reply(["t": "thumb", "rid": rid, "w": w, "h": h, "px": job.px, "data": true], data: jpg)
            }
        }
    }
}
