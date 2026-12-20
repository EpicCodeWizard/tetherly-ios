import Foundation
import Testing
@testable import ClipboardCore

@Suite struct FuzzTests {
    /// Random bytes never crash the decoder; they yield frames or a ProtocolError.
    @Test func randomData() {
        var rng = SplitMix64(seed: 0xC11B)
        for i in 0..<3000 {
            let n = Int.random(in: 0...200, using: &rng)
            var bytes = (0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) }
            // Half the inputs start with a valid magic and version so the header checks get exercised.
            if i % 2 == 0, n >= 6 { bytes.replaceSubrange(0..<5, with: FrameCodec.magic + [2]) }
            if i % 4 == 0, n >= 28 { bytes[5] = UInt8.random(in: 1...8, using: &rng); bytes[7] = 0; bytes[18] = 0; bytes[19] = 0 }
            _ = decodeCollecting(Data(bytes), chunks: [Int.random(in: 1...40, using: &rng)])
        }
    }

    /// Mutating single bytes of valid vectors never crashes; any error is a ProtocolError.
    @Test func bitFlips() {
        var rng = SplitMix64(seed: 99)
        for name in Vectors.okNames where Vectors.vector(name).size < 4096 {
            let data = Vectors.data(name)
            for _ in 0..<200 {
                var b = [UInt8](data)
                let i = Int.random(in: 0..<b.count, using: &rng)
                b[i] ^= UInt8.random(in: 1...255, using: &rng)
                let (frames, _) = decodeCollecting(Data(b))
                for f in frames { _ = FrameCodec.encode(f) }
            }
        }
    }

    /// Every truncation of every valid vector: the frames before the cut decode, then TRUNCATED (or a clean boundary).
    @Test(arguments: Vectors.okNames)
    func everyTruncation(_ name: String) throws {
        let data = Vectors.data(name)
        let full = try FrameDecoder.decodeAll(data)
        var boundaries: [Int] = [0]
        for f in full { boundaries.append(boundaries.last! + FrameCodec.encode(f).count) }
        let step = data.count > 20_000 ? 997 : 1
        var cut = 0
        while cut < data.count {
            let (frames, error) = decodeCollecting(data.prefix(cut))
            let complete = boundaries.lastIndex { $0 <= cut }!
            #expect(frames == Array(full.prefix(complete)), "cut \(cut)")
            if boundaries.contains(cut) {
                #expect(error == nil, "cut \(cut)")
            } else {
                #expect(error?.isTruncated == true, "cut \(cut): \(String(describing: error))")
            }
            cut += step
        }
    }

    /// Random chunk splits give the same frames as one append.
    @Test(arguments: Vectors.okNames)
    func randomChunkSplits(_ name: String) throws {
        let data = Vectors.data(name)
        let full = try FrameDecoder.decodeAll(data)
        var rng = SplitMix64(seed: UInt64(truncatingIfNeeded: name.hashValue))
        for _ in 0..<(data.count > 20_000 ? 5 : 40) {
            let sizes = (0..<8).map { _ in Int.random(in: 1...(data.count > 20_000 ? 70_000 : 64), using: &rng) }
            let (frames, error) = decodeCollecting(data, chunks: sizes)
            #expect(error == nil)
            #expect(frames == full)
        }
    }

    /// Random bundles survive encode, decode and assemble unchanged.
    @Test func randomBundlesRoundTrip() throws {
        var rng = SplitMix64(seed: 2026)
        let utis = [UTI.plainText, UTI.html, UTI.rtf, UTI.png, "public.data", "com.example.x"]
        for _ in 0..<200 {
            let items = (0..<Int.random(in: 0...5, using: &rng)).map { _ in
                ClipItem((0..<Int.random(in: 1...4, using: &rng)).enumerated().map { (k, _) in
                    let bytes = (0..<Int.random(in: 0...300, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }
                    if k == 3 {
                        let d = WinFormatDescriptor(kind: .standard, formatID: UInt32.random(in: 1...20, using: &rng))
                        return ClipRepresentation(uti: d.uti, data: Data(bytes), desc: d.encode())
                    }
                    return ClipRepresentation(uti: utis[k * 2 + Int.random(in: 0...1, using: &rng)],
                                              name: Bool.random(using: &rng) ? "f\(k) é.txt" : nil,
                                              data: Data(bytes), derived: Bool.random(using: &rng))
                })
            }
            let data = BundleEncoder.encode(items)
            let frames = try FrameDecoder.decodeAll(data)
            try SessionValidator.validate(frames, context: .bundleBody)
            var a = BundleAssembler()
            for f in frames { try a.consume(f) }
            #expect(a.items == items)
        }
    }
}
