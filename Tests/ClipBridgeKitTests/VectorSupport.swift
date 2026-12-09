import Foundation
@testable import ClipBridgeKit

/// protocol/test-vectors/manifest.json, as the tests need it.
struct VectorManifest: Decodable, Sendable {
    struct Expect: Decodable, Sendable {
        var decode: String
        var session: String?
        var error: String?
        var atFrame: Int?
        var header: String?
    }
    struct VDesc: Decodable, Sendable {
        var kind: UInt8, source: UInt8, status: UInt8, dflags: UInt8
        var formatId: UInt32, tymed: UInt32, aspect: UInt32, lindex: Int32, fname: String
    }
    struct VHello: Decodable, Sendable { var intent: UInt8, role: UInt8, features: UInt16, tokenHashHex: String }
    struct VError: Decodable, Sendable { var code: UInt16, message: String }
    struct VRep: Decodable, Sendable {
        var index: UInt16, flags: UInt8, status: UInt8, uti: String, name: String, payloadLen: UInt64
    }
    struct VManifest: Decodable, Sendable {
        var itemCount: Int, repCount: Int, mflags: UInt16, totalBytes: UInt64, reps: [VRep]
    }
    struct VFrame: Decodable, Sendable {
        var type: String, flags: UInt8, index: UInt16, count: UInt16, uti: String, name: String
        var descHex: String, payloadLen: UInt64, payloadSha256: String, payloadB64: String?
        var desc: VDesc?, hello: VHello?, error: VError?, statusJson: StatusReply?, manifest: VManifest?
    }
    struct Vector: Decodable, Sendable {
        var name: String, file: String, description: String, size: Int, sha256: String
        var expect: Expect
        var frames: [VFrame]?
    }
    struct Blob: Decodable, Sendable { var name: String, file: String, descHex: String, payloadSha256: String, payloadLen: Int }

    var protocolVersion: Int
    var headerSize: Int
    var vectors: [Vector]
    var blobs: [Blob]
}

enum Vectors {
    /// The folder holding protocol/, found by walking up from this file.
    static let root: URL = {
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while dir.path != "/" {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("protocol/test-vectors/manifest.json").path) {
                return dir
            }
            dir = dir.deletingLastPathComponent()
        }
        fatalError("protocol/test-vectors not found above \(#filePath)")
    }()

    static let dir = root.appendingPathComponent("protocol/test-vectors")

    static let manifest: VectorManifest = {
        let d = try! Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        let dec = JSONDecoder()
        dec.keyDecodingStrategy = .convertFromSnakeCase
        return try! dec.decode(VectorManifest.self, from: d)
    }()

    /// Raw JSON object, for fields with keys the snake-case strategy would mangle.
    static var rawManifest: [String: Any] {
        let d = try! Data(contentsOf: dir.appendingPathComponent("manifest.json"))
        return try! JSONSerialization.jsonObject(with: d) as! [String: Any]
    }

    static var all: [VectorManifest.Vector] { manifest.vectors }
    static var names: [String] { manifest.vectors.map(\.name) }
    static var okNames: [String] { manifest.vectors.filter { $0.expect.decode == "ok" }.map(\.name) }
    static var badNames: [String] { manifest.vectors.filter { $0.expect.decode != "ok" }.map(\.name) }

    static func vector(_ name: String) -> VectorManifest.Vector { all.first { $0.name == name }! }
    static func data(_ name: String) -> Data { try! Data(contentsOf: dir.appendingPathComponent(vector(name).file)) }
    static func blobData(_ b: VectorManifest.Blob) -> Data { try! Data(contentsOf: dir.appendingPathComponent(b.file)) }

    static let errorCodes: [String: ErrorCode?] = [
        "BAD_MAGIC": .badMagic, "BAD_VERSION": .badVersion, "BAD_FRAME": .badFrame, "TOO_LARGE": .tooLarge,
        "TIMEOUT": .timeout, "AUTH": .auth, "UNSUPPORTED": .unsupported, "EMPTY": .empty, "BUSY": .busy,
        "SEQUENCE": .sequence, "INTERNAL": .internalError, "TRUNCATED": nil,
    ]

    static let typeNames: [FrameType: String] = [
        .item: "ITEM", .end: "END", .ack: "ACK", .error: "ERROR", .hello: "HELLO",
        .statusRequest: "STATUS_REQUEST", .statusReply: "STATUS_REPLY", .bundleManifest: "BUNDLE_MANIFEST",
    ]
}

func hex(_ d: Data) -> String { Hex.lower([UInt8](d)) }

func unhex(_ s: String) -> Data {
    var out = Data()
    var it = s.utf8.makeIterator()
    func nib(_ c: UInt8) -> UInt8 { c <= 0x39 ? c - 0x30 : (c | 0x20) - 0x61 + 10 }
    while let a = it.next(), let b = it.next() { out.append(nib(a) << 4 | nib(b)) }
    return out
}

func sha(_ d: Data) -> String { hex(SHA256.hash(d)) }

/// Decodes a byte string; returns the frames decoded before any error and the error.
func decodeCollecting(_ data: Data, chunks: [Int]? = nil) -> (frames: [Frame], error: ProtocolError?) {
    var dec = FrameDecoder()
    var frames: [Frame] = []
    var off = 0
    let sizes = chunks ?? [data.count]
    var i = 0
    do {
        while off < data.count {
            let n = min(max(1, sizes[i % sizes.count]), data.count - off)
            dec.append(data.subdata(in: off..<(off + n)))
            off += n
            i += 1
            while let f = try dec.next() { frames.append(f) }
        }
        try dec.finish()
        return (frames, nil)
    } catch {
        return (frames, error)
    }
}

/// Small deterministic PRNG for the fuzz tests.
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
