import Foundation
import Testing
@testable import ClipBridgeKit

@Suite struct PairingTests {
    static let token = "q83vEjRWeJq83vEjRWeJq83vEjRWeJq83vEjRWeJ-_0"

    @Test func roundTrip() throws {
        for name in ["DESKTOP-1", "Robin's PC & co = 100% caf\u{e9} \u{1F30D}", "a+b?c#d/e"] {
            let r = PairingRecord(pcName: name, host: "192.168.1.20", port: 47433, token: Self.token)
            let url = PairingURL.make(r)
            #expect(url.scheme == "clipbridge")
            #expect(try PairingURL.parse(url) == r)
            #expect(try PairingURL.parse(url.absoluteString) == r)
        }
    }

    @Test func encodesValues() {
        let r = PairingRecord(pcName: "My PC&x", host: "10.0.0.2", port: 1, token: Self.token)
        #expect(PairingURL.make(r).absoluteString
                == "clipbridge://pair?v=2&name=My%20PC%26x&host=10.0.0.2&port=1&token=\(Self.token)")
    }

    @Test func parsesForeignEncoding() throws {
        // As written by another encoder (C# Uri.EscapeDataString), lowercase hex and key order changed.
        let u = URL(string: "clipbridge://pair?token=\(Self.token)&port=47433&host=192.168.1.20&name=caf%c3%a9%20PC&v=2")!
        let r = try PairingURL.parse(u)
        #expect(r.pcName == "caf\u{e9} PC")
        #expect(r.port == 47433)
    }

    @Test func rejects() {
        let t = Self.token
        let cases: [(String, PairingError)] = [
            ("https://pair?v=2&name=a&host=h&port=1&token=\(t)", .notPairingURL),
            ("clipbridge://start", .notPairingURL),
            ("clipbridge://pair?name=a&host=h&port=1&token=\(t)", .missingField("v")),
            ("clipbridge://pair?v=1&name=a&host=h&port=1&token=\(t)", .unsupportedVersion),
            ("clipbridge://pair?v=2&host=h&port=1&token=\(t)", .missingField("name")),
            ("clipbridge://pair?v=2&name=a&port=1&token=\(t)", .missingField("host")),
            ("clipbridge://pair?v=2&name=a&host=h&port=0&token=\(t)", .badPort),
            ("clipbridge://pair?v=2&name=a&host=h&port=65536&token=\(t)", .badPort),
            ("clipbridge://pair?v=2&name=a&host=h&port=-1&token=\(t)", .badPort),
            ("clipbridge://pair?v=2&name=a&host=h&port=1&token=short", .badToken),
            ("clipbridge://pair?v=2&name=a&host=h&port=1&token=\(t.dropLast())=", .badToken),
            ("clipbridge://pair?v=2&v=2&name=a&host=h&port=1&token=\(t)", .notPairingURL),
        ]
        for (s, e) in cases {
            #expect(throws: e, "\(s)") { try PairingURL.parse(URL(string: s)!) }
        }
    }

    @Test func errorTextIsShortSentenceCase() {
        for e: PairingError in [.notPairingURL, .unsupportedVersion, .missingField("x"), .badPort, .badToken] {
            let s = e.localizedDescription
            #expect(s.first?.isUppercase == true)
            #expect(!s.contains("\u{2014}") && !s.contains("\u{2013}") && !s.contains(" - "))
            #expect(s.count < 60)
        }
    }
}
