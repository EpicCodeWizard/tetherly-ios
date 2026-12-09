import Foundation
import Testing
@testable import ClipBridgeKit

@Suite struct UIModelFormattingTests {
    @Test func bytes() {
        #expect(UIFormat.bytes(0) == "0 B")
        #expect(UIFormat.bytes(999) == "999 B")
        #expect(UIFormat.bytes(1000) == "1 KB")
        #expect(UIFormat.bytes(1500) == "1.5 KB")
        #expect(UIFormat.bytes(12_340) == "12 KB")
        #expect(UIFormat.bytes(999_600) == "1 MB")
        #expect(UIFormat.bytes(64 * 1024 * 1024) == "67 MB")
        #expect(UIFormat.bytes(1_250_000_000) == "1.3 GB")
        #expect(UIFormat.bytes(-5) == "0 B")
    }

    @Test func duration() {
        #expect(UIFormat.duration(ms: 0) == "0 ms")
        #expect(UIFormat.duration(ms: 85) == "85 ms")
        #expect(UIFormat.duration(ms: 1000) == "1 s")
        #expect(UIFormat.duration(ms: 1240) == "1.2 s")
        #expect(UIFormat.duration(ms: 12_400) == "12 s")
    }

    @Test func itemsAndRelative() {
        #expect(UIFormat.items(1) == "1 item")
        #expect(UIFormat.items(0) == "0 items")
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(UIFormat.relative(now.addingTimeInterval(-10), now: now) == "Just now")
        #expect(UIFormat.relative(now.addingTimeInterval(-300), now: now) == "5 min ago")
        #expect(UIFormat.relative(now.addingTimeInterval(-7200), now: now) == "2 h ago")
        #expect(UIFormat.relative(now.addingTimeInterval(-3 * 86400), now: now) == "3 d ago")
        #expect(UIFormat.relative(now.addingTimeInterval(60), now: now) == "Just now")
    }

    @Test func utis() {
        #expect(UIFormat.uti(UTI.plainText) == "plain text")
        #expect(UIFormat.uti("com.clipbridge.win.CF_UNICODETEXT") == "Windows CF_UNICODETEXT")
        #expect(UIFormat.uti("com.adobe.pdf") == "com.adobe.pdf")
        #expect(UIFormat.utiList([UTI.png, UTI.png, UTI.html]) == "PNG, HTML")
        #expect(UIFormat.utiList([]) == "None")
    }
}

@Suite struct UIModelStatusTests {
    func run(_ status: String, message: String? = nil, items: Int = 2, bytes: Int64 = 1500,
             mode: BridgeMode? = .wired) -> RunRecord {
        RunRecord(id: 1, kind: .send, at: Date(), status: status, mode: mode, items: items, bytes: bytes,
                  utis: [UTI.plainText], ms: 85, message: message)
    }

    @Test func runStatus() {
        #expect(StatusText.runStatus(run("sent")) == "Sent")
        #expect(StatusText.runStatus(run("sent-full-fidelity")) == "Sent with full fidelity")
        #expect(StatusText.runStatus(run("done")) == "Copied to clipboard")
        #expect(StatusText.runStatus(run("error", message: "PC not reachable (wired)")) == "PC not reachable (wired)")
        #expect(StatusText.runStatus(run("error")) == "Failed")
        #expect(StatusText.runStatus(run("weird")) == "Weird")
        #expect(StatusText.isFailure(run("error")))
    }

    @Test func runDetails() {
        #expect(StatusText.runDetails(run("sent")) == "2 items, 1.5 KB, 85 ms, wired (USB)")
        #expect(StatusText.runDetails(run("empty", items: 0, bytes: 0, mode: nil)) == "85 ms")
        #expect(StatusText.lastRun(nil) == "No runs yet")
        #expect(StatusText.lastRun(run("sent")) == "Send: Sent")
    }

    @Test func connectionTest() {
        let ok = BridgeStatusResult(reachable: true, mode: .wireless, pcName: "Desk")
        #expect(StatusText.connectionTest(ok) == "Connected to Desk, wireless (Wi-Fi)")
        #expect(StatusText.connectionTest(BridgeStatusResult(reachable: true)) == "Connected to PC")
        #expect(StatusText.connectionTest(BridgeStatusResult(reachable: false)) == "PC not reachable")
        #expect(StatusText.connectionTest(BridgeStatusResult(reachable: false, message: "Timed out")) == "Timed out")
    }

    @Test func health() {
        #expect(AppHealth(serverRunning: false, keepAliveRunning: false, paired: true).state == .starting)
        #expect(AppHealth(serverRunning: true, keepAliveRunning: true, paired: false).state == .notPaired)
        #expect(AppHealth(serverRunning: true, keepAliveRunning: false, paired: true).state == .keepAliveOff)
        #expect(AppHealth(serverRunning: true, keepAliveRunning: true, paired: true).state == .ready)
    }

    @Test func launchRoute() {
        #expect(LaunchRoute(url: URL(string: "clipbridge://start")!) == .start)
        #expect(LaunchRoute(url: URL(string: "clipbridge://send?full=1")!) == .send)
        #expect(LaunchRoute(url: URL(string: "CLIPBRIDGE://receive?apply=3")!) == .receive)
        #expect(LaunchRoute(url: URL(string: "clipbridge://pair?v=2")!) == .pair)
        #expect(LaunchRoute(url: URL(string: "https://example.com")!) == .other)
        #expect(LaunchRoute.start.fromShortcut && !LaunchRoute.pair.fromShortcut)
    }
}

@Suite struct UIModelPairingTests {
    @Test func parsesProtocolLink() throws {
        let r = try PairingLink.parse(" clipbridge://pair?v=2&name=My%20PC&host=192.168.1.20&port=47433&token=ab%2Bc_9 \n").get()
        #expect(r == PairingRecord(pcName: "My PC", host: "192.168.1.20", port: 47433, token: "ab+c_9"))
    }

    @Test func rejectsBadLinks() {
        #expect(PairingLink.parse("") == .failure(.empty))
        #expect(PairingLink.parse("https://pair?host=a") == .failure(.notPairingLink))
        #expect(PairingLink.parse("clipbridge://start") == .failure(.notPairingLink))
        #expect(PairingLink.parse("clipbridge://pair?v=1&host=a&port=1&token=t") == .failure(.wrongVersion))
        #expect(PairingLink.parse("clipbridge://pair?v=2&port=1&token=t") == .failure(.missingHost))
        #expect(PairingLink.parse("clipbridge://pair?v=2&host=a&port=0&token=t") == .failure(.badPort))
        #expect(PairingLink.parse("clipbridge://pair?v=2&host=a&port=70000&token=t") == .failure(.badPort))
        #expect(PairingLink.parse("clipbridge://pair?v=2&host=a&port=1") == .failure(.missingToken))
    }

    @Test func validatesFields() {
        #expect(PairingLink.validate(name: "", host: "desk.local", port: "47433", token: "x").map(\.pcName) == .success("PC"))
        #expect(PairingLink.validate(name: "", host: "bad host", port: "1", token: "x") == .failure(.badHost))
        #expect(PairingLink.validate(name: "", host: "300.1.1.1", port: "1", token: "x") == .failure(.badHost))
        #expect(PairingLink.validate(name: "", host: "a", port: "x", token: "x") == .failure(.badPort))
        #expect(PairingLink.validate(name: "", host: "a", port: "1", token: "a b") == .failure(.badToken))
        #expect(PairingLink.validate(name: String(repeating: "n", count: 256), host: "a", port: "1", token: "x")
                == .failure(.badName))
        #expect(PairingLink.isValidHost("fe80::1%en0"))
        #expect(PairingLink.isValidHost("10.0.0.1"))
        #expect(!PairingLink.isValidHost("-bad.local"))
    }

    @Test func buildsLinkThatRoundTrips() throws {
        let rec = PairingRecord(pcName: "Robin's PC & co", host: "192.168.1.20", port: 47433, token: "a+b/c=d")
        let url = PairingLink.url(for: rec)
        #expect(url.absoluteString.hasPrefix("clipbridge://pair?v=2&name=Robin%27s%20PC%20%26%20co&host=192.168.1.20&port=47433&token="))
        #expect(!url.absoluteString.contains("+"))
        #expect(try PairingLink.parse(url.absoluteString).get() == rec)
        #expect(try PairingLink.url(name: "Desk", host: "desk.local", port: "1", token: "t").get().absoluteString
                == "clipbridge://pair?v=2&name=Desk&host=desk.local&port=1&token=t")
    }
}

@Suite struct UIModelShortcutLinksTests {
    @Test func decodes() throws {
        let data = Data(#"{"sendURL":"https://www.icloud.com/shortcuts/abc","receiveURL":""}"#.utf8)
        let links = try #require(ShortcutLinks.decode(data))
        #expect(links.sendURL?.absoluteString == "https://www.icloud.com/shortcuts/abc")
        #expect(links.receiveURL == nil)
        #expect(ShortcutLinks.decode(links.encoded()) == links)
    }

    @Test func rejectsUnusable() {
        #expect(ShortcutLinks.decode(Data("nope".utf8)) == nil)
        #expect(ShortcutLinks.decode(Data(#"{"sendURL":"","receiveURL":""}"#.utf8)) == nil)
        #expect(ShortcutLinks.decode(Data(#"{"sendURL":"http://x.com/a","receiveURL":"javascript:1"}"#.utf8)) == nil)
        #expect(ShortcutLinks.decode(Data("{}".utf8)) == nil)
    }

    @Test func resolveOrder() {
        let a = ShortcutLinks(sendURL: URL(string: "https://a.com/1"))
        let b = ShortcutLinks(receiveURL: URL(string: "https://b.com/2"))
        let empty = ShortcutLinks()
        #expect(ShortcutLinks.resolve(remote: a, cached: b, bundled: empty) == a)
        #expect(ShortcutLinks.resolve(remote: nil, cached: b, bundled: empty) == b)
        #expect(ShortcutLinks.resolve(remote: empty, cached: nil, bundled: a) == a)
        #expect(ShortcutLinks.resolve(remote: nil, cached: nil, bundled: empty) == empty)
    }

    @Test func configPlaceholder() {
        #expect(ShortcutLinksConfig.remoteURL.isEmpty)
        #expect(ShortcutLinksConfig.remoteEndpoint == nil)
        #expect(!ShortcutLinksConfig.bundled.hasAny)
    }
}

@Suite struct UIModelCopyTests {
    var allCopy: [String] {
        var s: [String] = [AppHealth.howItWorks, ShortcutGuide.intro, ShortcutGuide.linksNotSet,
                           ShortcutGuide.pasteTitle, ShortcutGuide.pasteSummary, ShortcutGuide.pasteButton,
                           LaunchRoute.swipeBack, SettingsText.fullFidelityTitle, SettingsText.keepWindowsFormatsTitle]
        s += ShortcutGuide.pasteSteps
        s += [ShortcutGuide.fasterTitle, ShortcutGuide.fasterSummary, ShortcutGuide.heartbeatCurrent, ShortcutGuide.heartbeatMissing]
        s += ShortcutGuide.fasterSteps
        for e in [ShortcutGuide.send, ShortcutGuide.receive] {
            s += [e.title, e.summary, e.addButton] + ShortcutGuide.controlCenterSteps(for: e)
        }
        for v in AppSettings.FullFidelity.allCases { let t = SettingsText.fullFidelity(v); s += [t.label, t.detail] }
        for v in AppSettings.KeepWindowsFormats.allCases { let t = SettingsText.keepWindowsFormats(v); s += [t.label, t.detail] }
        let errors: [PairingInputError] = [.empty, .notPairingLink, .wrongVersion, .missingHost, .badHost, .badPort,
                                           .missingToken, .badToken, .badName]
        s += errors.map(\.message)
        for (a, k, p) in [(true, true, true), (true, false, true), (true, true, false), (false, true, true)] {
            let h = AppHealth(serverRunning: a, keepAliveRunning: k, paired: p); s += [h.headline, h.detail]
        }
        return s
    }

    @Test func noDashesOrEmojis() {
        for text in allCopy {
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "\(text)")
            #expect(!text.unicodeScalars.contains { $0.properties.isEmojiPresentation }, "\(text)")
            #expect(text.first.map { !$0.isLowercase } ?? true, "\(text)")
        }
    }

    @Test func controlCenterGlyphs() {
        #expect(ShortcutGuide.send.glyph == "square.and.arrow.up")
        #expect(ShortcutGuide.receive.glyph == "square.and.arrow.down")
        #expect(ShortcutGuide.controlCenterSteps(for: ShortcutGuide.send).last?.contains("share") == true)
    }
}
