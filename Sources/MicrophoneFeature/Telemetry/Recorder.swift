import MicrophoneRuntime
import Foundation

/// Writes exactly what is sent to the computer into a WAV file. The audio thread only copies bytes
/// into a lock-free ring; this class drains it on a utility queue every 100 ms.
final class Recorder: @unchecked Sendable {
    static var directory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let dir = docs.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private let rt: OpaquePointer
    private let ring: UnsafeMutablePointer<cm_byte_ring>
    private let queue = DispatchQueue(label: "com.tetherly.dev.microphone.recorder", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var file: FileHandle?
    private var url: URL?
    private var dataBytes: UInt64 = 0
    private var buffer = [UInt8](repeating: 0, count: 1 << 20)

    init(engine: AudioEngine) {
        rt = engine.rt
        ring = cm_audio_recorder_ring(engine.rt)
    }

    func start(sampleRate: Int, channels: Int, sampleFormat: UInt8) -> URL? {
        queue.sync {
            guard file == nil else { return url }
            let name = "Recording \(Self.stamp()).wav"
            let u = Self.directory.appendingPathComponent(name)
            guard FileManager.default.createFile(atPath: u.path, contents: Self.header(rate: sampleRate, channels: channels, format: sampleFormat, dataBytes: 0)),
                  let h = try? FileHandle(forWritingTo: u) else { return nil }
            _ = try? h.seekToEnd()
            cm_byte_ring_clear(ring)
            file = h
            url = u
            dataBytes = 0
            header = (sampleRate, channels, sampleFormat)
            cm_audio_set_recording(rt, true)
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
            t.setEventHandler { [unowned self] in self.drainLocked() }
            t.resume()
            timer = t
            bootCheckpoint("recorder: started \(name)")
            return u
        }
    }

    private var header: (Int, Int, UInt8) = (48000, 1, UInt8(CM_FMT_F32))

    @discardableResult
    func stop() -> URL? {
        queue.sync {
            guard let h = file else { return nil }
            cm_audio_set_recording(rt, false)
            timer?.cancel()
            timer = nil
            drainLocked()
            let hdr = Self.header(rate: header.0, channels: header.1, format: header.2, dataBytes: dataBytes)
            try? h.seek(toOffset: 0)
            h.write(Data(hdr))
            try? h.close()
            file = nil
            bootCheckpoint("recorder: stopped, \(dataBytes) bytes")
            return url
        }
    }

    var isRecording: Bool { queue.sync { file != nil } }

    private func drainLocked() {
        guard let h = file else { return }
        while true {
            let n = buffer.withUnsafeMutableBytes { cm_byte_ring_read(ring, $0.baseAddress, UInt64($0.count)) }
            if n == 0 { break }
            h.write(Data(buffer[0..<Int(n)]))
            dataBytes += n
        }
    }

    static func recordings() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return urls.filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return f.string(from: Date())
    }

    static func header(rate: Int, channels: Int, format: UInt8, dataBytes: UInt64) -> Data {
        let bytes = Int(cm_sample_bytes(format))
        let isFloat = format == UInt8(CM_FMT_F32)
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        let data = UInt32(min(dataBytes, UInt64(UInt32.max - 64)))
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + data)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16)
        u16(isFloat ? 3 : 1); u16(UInt16(channels)); u32(UInt32(rate))
        u32(UInt32(rate * channels * bytes)); u16(UInt16(channels * bytes)); u16(UInt16(bytes * 8))
        d.append(contentsOf: Array("data".utf8)); u32(data)
        return d
    }
}
