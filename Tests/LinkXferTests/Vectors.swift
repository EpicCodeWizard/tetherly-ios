import Foundation

/// Locates ios-app/protocol/test-vectors from this file's path and reads the shared JSON.
enum Vectors {
    static let dir: URL = {
        var u = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: u.appendingPathComponent("protocol/test-vectors/manifest.json").path) {
                return u.appendingPathComponent("protocol/test-vectors")
            }
            u = u.deletingLastPathComponent()
        }
        fatalError("protocol/test-vectors not found above \(#filePath)")
    }()

    static func json(_ rel: String) -> [String: Any] {
        let d = try! Data(contentsOf: dir.appendingPathComponent(rel))
        return try! JSONSerialization.jsonObject(with: d) as! [String: Any]
    }
}

func hexBytes(_ s: String) -> [UInt8] {
    var out: [UInt8] = []
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}

func hexString(_ b: [UInt8]) -> String { b.map { String(format: "%02x", $0) }.joined() }

func pattern(_ n: Int, _ mul: Int) -> [UInt8] { (0..<n).map { UInt8(truncatingIfNeeded: (($0 * mul + $0 / 7) % 251)) } }
