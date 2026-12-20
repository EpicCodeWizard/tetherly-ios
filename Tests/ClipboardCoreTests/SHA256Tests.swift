import Foundation
import Testing
@testable import ClipboardCore

@Suite struct SHA256Tests {
    // FIPS 180-4 / NIST CSRC example vectors.
    static let cases: [(String, String)] = [
        ("", "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"),
        ("abc", "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"),
        ("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq",
         "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1"),
        ("abcdefghbcdefghicdefghijdefghijkefghijklfghijklmghijklmnhijklmnoijklmnopjklmnopqklmnopqrlmnopqrsmnopqrstnopqrstu",
         "cf5b16a778af8380036ce59e7b0492370b249b11e8f07a51afac45037afee9d1"),
    ]

    @Test func fipsVectors() {
        for (msg, digest) in Self.cases { #expect(sha(Data(msg.utf8)) == digest, "\(msg.prefix(8))") }
    }

    @Test func millionA() {
        #expect(sha(Data(repeating: 0x61, count: 1_000_000))
                == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0")
    }

    @Test func paddingBoundaries() {
        // Lengths around the 55/56/64-byte padding edges, streamed in odd pieces, must match one-shot hashing.
        var rng = SplitMix64(seed: 7)
        for n in [0, 1, 55, 56, 57, 63, 64, 65, 119, 120, 127, 128, 129, 1000] {
            let data = Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &rng) })
            var s = SHA256()
            var off = 0
            while off < n {
                let k = min(n - off, Int.random(in: 1...70, using: &rng))
                s.update(data.subdata(in: off..<(off + k)))
                off += k
            }
            #expect(s.finalize() == SHA256.hash(data), "n=\(n)")
        }
    }

    @Test func vectorFileHashes() {
        // Every vector file's sha256 in the manifest was computed by Python's hashlib.
        for v in Vectors.all { #expect(sha(Vectors.data(v.name)) == v.sha256) }
    }
}
