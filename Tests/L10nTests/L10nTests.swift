import Foundation
import XCTest
@testable import L10n

final class L10nTests: XCTestCase {
    func testTableLoads() {
        XCTAssertFalse(L10n.table.isEmpty)
    }

    func testInterpolation() {
        let t = L10n.parse(Data(#"{"a":{"b":"Forget {name} on {pc}?"}}"#.utf8))
        XCTAssertEqual(t["a.b"], "Forget {name} on {pc}?")
        var s = t["a.b"]!
        for (k, v) in ["name": "X", "pc": "Desk"] { s = s.replacingOccurrences(of: "{\(k)}", with: v) }
        XCTAssertEqual(s, "Forget X on Desk?")
    }

    /// Every literal key passed to L("...") in Sources is in en.json.
    func testEveryUsedKeyExists() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let regex = try NSRegularExpression(pattern: #"\bL\("([A-Za-z0-9_.]+)""#)
        var missing: [String] = []
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)!
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let range = NSRange(text.startIndex..., in: text)
            for m in regex.matches(in: text, range: range) {
                let key = String(text[Range(m.range(at: 1), in: text)!])
                if L10n.table[key] == nil { missing.append("\(url.lastPathComponent): \(key)") }
            }
        }
        XCTAssertEqual(missing, [], "keys missing from en.json")
    }
}
