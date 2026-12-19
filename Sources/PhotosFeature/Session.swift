import DataLink
import Foundation
import Photos
import PhotosWire

/// One PC channel to the "photos" service. The PC keeps listing on an interactive channel and
/// thumbnails, originals and uploads on bulk ones, but any channel takes any op; originals and
/// uploads run one at a time per channel, since their data frames follow their header.
final class Session: @unchecked Sendable {
    let ch: DataChannel
    /// Bluetooth: smaller thumbnails and data chunks
    let low: Bool
    private(set) var alive = true
    private(set) var subscribed = false

    private let out: AsyncStream<(Data, CheckedContinuation<Void, Error>?)>.Continuation
    private let sender: Task<Void, Never>
    private let lock = NSLock()
    /// originals the PC cancelled; checked between chunks
    private var cancelled: Set<Int> = []
    /// originals run one after another
    private var chain: Task<Void, Never>?
    private var upload: Upload?

    init(_ ch: DataChannel) {
        self.ch = ch
        low = ch.transport == .bluetooth
        let (stream, cont) = AsyncStream<(Data, CheckedContinuation<Void, Error>?)>.makeStream()
        out = cont
        // one sender keeps frames in order; send() waits for the link's back pressure
        sender = Task {
            var failed = false
            for await (d, done) in stream {
                if failed { done?.resume(throwing: CancellationError()); continue }
                do { try await ch.send(d); done?.resume() } catch { failed = true; done?.resume(throwing: error) }
            }
        }
    }

    // MARK: sending

    /// Queued without waiting (replies, notices, thumbnails).
    func reply(_ obj: [String: Any], data: Data? = nil) {
        var d = PhotosWire.jsonFrame(obj)
        if let data { d.append(PhotosWire.frame(PhotosWire.data, data)) }
        out.yield((d, nil))
    }

    /// Waits until the link took the bytes: streams never run ahead of the transport.
    func send(_ d: Data) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            if case .terminated = out.yield((d, c)) { c.resume(throwing: CancellationError()) }
        }
    }

    func isCancelled(_ rid: Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !alive || cancelled.contains(rid)
    }

    // MARK: serving

    /// Runs for the channel's life.
    func serve() async {
        var reader = PhotosFrameReader()
        do {
            for try await chunk in ch.incoming {
                reader.push(chunk)
                while let f = try reader.next() {
                    switch f {
                    case .message(let m): handle(m)
                    case .bytes(let d): uploadBytes(d)
                    }
                }
            }
        } catch {}
        end()
    }

    func end() {
        lock.lock()
        guard alive else { lock.unlock(); return }
        alive = false
        let up = upload
        upload = nil
        lock.unlock()
        up?.discard()
        chain?.cancel()
        out.finish()
        ch.close()
    }

    private func handle(_ m: [String: Any]) {
        let op = m["op"] as? String ?? ""
        let rid = (m["rid"] as? NSNumber)?.intValue ?? 0
        if op == "hello" {
            reply(["t": "hello", "rid": rid, "v": PhotosWire.version, "access": Library.accessText, "on": PhotosServer.shared.enabled])
            return
        }
        if op == "cancel" { cancel(rid); return }
        guard PhotosServer.shared.enabled else {
            reply(["t": "error", "rid": rid, "code": "off", "msg": "Photos is off in the Tetherly app on the phone"])
            if op == "upload" { skipUpload(m) }
            return
        }
        guard Library.authorized else {
            reply(["t": "error", "rid": rid, "code": "access", "msg": "the Tetherly app has no access to Photos"])
            if op == "upload" { skipUpload(m) }
            return
        }
        switch op {
        case "albums":
            Library.shared.queue.async { self.reply(["t": "albums", "rid": rid, "albums": Library.shared.albums()]) }
        case "list":
            let album = m["album"] as? String ?? ""
            let offset = (m["offset"] as? NSNumber)?.intValue ?? 0
            let limit = (m["limit"] as? NSNumber)?.intValue ?? 200
            Library.shared.queue.async {
                if var page = Library.shared.list(album: album, offset: offset, limit: limit) {
                    page["t"] = "list"; page["rid"] = rid
                    self.reply(page)
                } else {
                    self.reply(["t": "error", "rid": rid, "code": "gone", "msg": "no such album"])
                }
            }
        case "subscribe":
            lock.lock(); subscribed = true; lock.unlock()
            Library.shared.queue.async { Library.shared.observe() }
            reply(["t": "subscribed", "rid": rid])
        case "thumb":
            guard let id = m["id"] as? String else { return }
            let px = (m["px"] as? NSNumber)?.intValue ?? 256
            Thumbs.shared.enqueue(self, rid: rid, id: id, px: px, prefetch: m["prefetch"] as? Bool ?? false)
        case "original":
            let prev = chain
            chain = Task { [weak self] in
                await prev?.value
                await self?.original(rid, m)
            }
        case "upload":
            beginUpload(rid, m)
        case "info":
            guard let id = m["id"] as? String else { return }
            Task {
                guard var o = await Details.info(id) else {
                    self.reply(["t": "error", "rid": rid, "code": "gone", "msg": "no such asset"])
                    return
                }
                o["t"] = "info"; o["rid"] = rid
                self.reply(o)
            }
        case "favorite":
            guard let id = m["id"] as? String else { return }
            let on = m["on"] as? Bool ?? true
            Task {
                do {
                    try await Details.favorite(id, on)
                    self.reply(["t": "favorite", "rid": rid, "id": id, "fav": on])
                } catch {
                    self.reply(["t": "error", "rid": rid, "code": "failed", "msg": error.localizedDescription])
                }
            }
        case "create_album":
            let title = (m["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else {
                reply(["t": "error", "rid": rid, "code": "failed", "msg": "the album needs a name"])
                return
            }
            Task {
                do {
                    let id = try await Details.createAlbum(title)
                    self.reply(["t": "album", "rid": rid, "id": id, "title": title])
                } catch {
                    self.reply(["t": "error", "rid": rid, "code": "failed", "msg": error.localizedDescription])
                }
            }
        default:
            reply(["t": "error", "rid": rid, "code": "unknown", "msg": "unknown op \(op)"])
        }
    }

    private func cancel(_ rid: Int) {
        Thumbs.shared.cancel(rid)
        lock.lock()
        // thumbnail rids land here too and are never cleared by an original
        if cancelled.count > 4096 { cancelled.removeAll() }
        cancelled.insert(rid)
        lock.unlock()
    }

    // MARK: originals

    private func original(_ rid: Int, _ m: [String: Any]) async {
        defer { lock.lock(); cancelled.remove(rid); lock.unlock() }
        guard !isCancelled(rid) else { return }
        guard let id = m["id"] as? String,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            reply(["t": "error", "rid": rid, "code": "gone", "msg": "no such asset"])
            return
        }
        var skip: [Int: Int64] = [:]
        for (k, v) in (m["skip"] as? [String: Any]) ?? [:] {
            if let i = Int(k), let n = (v as? NSNumber)?.int64Value { skip[i] = n }
        }
        let jpeg = m["jpeg"] as? Bool ?? false
        // videos as H.264 MP4 for a PC that cannot play HEVC; without it the originals go untouched
        let h264 = m["h264"] as? Bool ?? false
        let parts = Originals.parts(asset, edited: m["edited"] as? Bool ?? false, live: m["live"] as? Bool ?? true)
        guard !parts.isEmpty else {
            reply(["t": "error", "rid": rid, "code": "gone", "msg": "the asset has no data"])
            return
        }
        reply(["t": "meta", "rid": rid, "id": id, "kind": Library.kind(asset), "created": Library.ms(asset.creationDate),
               "parts": parts.enumerated().map { i, p in p.describe(i, jpeg: jpeg, h264: h264) }])
        // the PC checks its folder before asking for bytes
        if m["meta_only"] as? Bool == true { return }
        do {
            for (i, p) in parts.enumerated() {
                let offset = skip[i] ?? 0
                let total: Int64
                if h264 && p.isVideo {
                    let url = try await Originals.h264(asset, p, cancelled: { [weak self] in self?.isCancelled(rid) ?? true }) { [weak self] f in
                        self?.progress(rid, i, f)
                    }
                    let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
                    reply(["t": "part", "rid": rid, "part": i, "name": p.sentName(jpeg: jpeg, h264: h264), "size": size, "offset": offset])
                    total = try await sendFile(url, from: min(offset, size), size: size, rid)
                } else if jpeg && p.isHEIF {
                    let whole = try await Originals.wholeData(p.resource) { [weak self] f in self?.progress(rid, i, f) }
                    let jpg = Originals.toJPEG(whole) ?? whole
                    let name = Originals.jpegName(p.name)
                    reply(["t": "part", "rid": rid, "part": i, "name": name, "size": jpg.count, "offset": offset])
                    total = try await sendSlices(jpg, from: Int(min(offset, Int64(jpg.count))), rid)
                } else {
                    var size: Any = NSNull()
                    if let s = p.size { size = s }
                    reply(["t": "part", "rid": rid, "part": i, "name": p.name, "size": size, "offset": offset])
                    total = try await Originals.stream(p.resource, from: offset, session: self, rid: rid) { [weak self] f in
                        self?.progress(rid, i, f)
                    }
                }
                reply(["t": "part_end", "rid": rid, "part": i, "bytes": total])
            }
            reply(["t": "done", "rid": rid])
        } catch {
            let code = isCancelled(rid) ? "cancelled" : "failed"
            reply(["t": "error", "rid": rid, "code": code, "msg": error.localizedDescription])
        }
    }

    var chunkSize: Int { low ? PhotosWire.chunkLow : PhotosWire.chunk }

    /// Sends `d[from...]` as data frames; returns the part's full size.
    private func sendSlices(_ d: Data, from: Int, _ rid: Int) async throws -> Int64 {
        var at = from
        while at < d.count {
            if isCancelled(rid) { throw CancellationError() }
            let end = min(d.count, at + chunkSize)
            try await send(PhotosWire.frame(PhotosWire.data, d.subdata(in: at..<end)))
            at = end
        }
        return Int64(d.count)
    }

    /// Sends a file from `from` as data frames; returns its full size.
    private func sendFile(_ url: URL, from: Int64, size: Int64, _ rid: Int) async throws -> Int64 {
        let fh = try FileHandle(forReadingFrom: url)
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(max(0, from)))
        while true {
            if isCancelled(rid) { throw CancellationError() }
            guard let d = try fh.read(upToCount: chunkSize), !d.isEmpty else { break }
            try await send(PhotosWire.frame(PhotosWire.data, d))
        }
        return size
    }

    private var lastProgress: [Int: Double] = [:]

    /// iCloud download progress, at most every whole percent.
    private func progress(_ rid: Int, _ part: Int, _ f: Double) {
        lock.lock()
        let key = rid &* 16 &+ part
        let prev = lastProgress[key] ?? -1
        let send = f >= 1 || f - prev >= 0.01
        if send { lastProgress[key] = f }
        lock.unlock()
        if send { reply(["t": "progress", "rid": rid, "part": part, "phase": "icloud", "fraction": f]) }
    }

    // MARK: uploads

    private func beginUpload(_ rid: Int, _ m: [String: Any]) {
        do {
            let u = try Upload(rid: rid, m)
            if u.complete { finishUpload(u); return }
            lock.lock(); upload = u; lock.unlock()
        } catch {
            reply(["t": "error", "rid": rid, "code": "failed", "msg": error.localizedDescription])
            skipUpload(m)
        }
    }

    /// The file bytes still arrive after a refused upload: they are counted and dropped.
    private func skipUpload(_ m: [String: Any]) {
        let files = (m["files"] as? [[String: Any]]) ?? []
        let n = files.reduce(Int64(0)) { $0 + ((($1["size"] as? NSNumber)?.int64Value) ?? 0) }
        guard n > 0 else { return }
        lock.lock(); upload = Upload.sink(n); lock.unlock()
    }

    private func uploadBytes(_ d: Data) {
        lock.lock(); let u = upload; lock.unlock()
        guard let u else { return }
        do {
            try u.write(d)
        } catch {
            reply(["t": "error", "rid": u.rid, "code": "failed", "msg": error.localizedDescription])
            u.failed = true
        }
        if u.complete {
            lock.lock(); if upload === u { upload = nil }; lock.unlock()
            if !u.failed && !u.isSink { finishUpload(u) } else { u.discard() }
        }
    }

    private func finishUpload(_ u: Upload) {
        Task {
            do {
                let id = try await u.save()
                reply(["t": "uploaded", "rid": u.rid, "id": id])
            } catch {
                reply(["t": "error", "rid": u.rid, "code": "failed", "msg": error.localizedDescription])
            }
            u.discard()
        }
    }
}
