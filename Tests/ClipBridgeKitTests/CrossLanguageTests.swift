import Foundation
import Testing
@testable import ClipBridgeKit

/// With CLIPBRIDGE_CROSS_OUT=<dir>, writes every valid vector as re-encoded by Swift to <dir>/<name>.bin.
/// Session-valid bundles are rebuilt from their decoded items (BundleEncoder), the rest from the decoded frames.
@Suite struct CrossLanguageTests {
    @Test func writeReencodedVectors() throws {
        let out = ProcessInfo.processInfo.environment["CLIPBRIDGE_CROSS_OUT"]
        var written = 0
        for name in Vectors.okNames {
            let original = Vectors.data(name)
            let frames = try FrameDecoder.decodeAll(original)
            let bytes = try rebuildFromSemantics(frames) ?? FrameCodec.encode(frames)
            #expect(bytes == original, "\(name)")
            if let out {
                let dir = URL(fileURLWithPath: out, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try bytes.write(to: dir.appendingPathComponent(name + ".bin"))
                written += 1
            }
        }
        if out != nil { #expect(written == Vectors.okNames.count) }
    }
}
