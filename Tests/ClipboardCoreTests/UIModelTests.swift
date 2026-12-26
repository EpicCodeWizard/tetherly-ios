import Foundation
import Testing
@testable import ClipboardCore

@Suite struct UIModelCopyTests {
    var allCopy: [String] {
        var s: [String] = [ShortcutGuide.intro, ShortcutGuide.setupButton, ShortcutGuide.setupTitle,
                           ShortcutGuide.installTitle, ShortcutGuide.installFooter,
                           ShortcutGuide.linksFailed, ShortcutGuide.retry,
                           ShortcutGuide.controlCenterTitle, ShortcutGuide.controlCenterFooter,
                           ShortcutGuide.folderTitle, ShortcutGuide.folderSummary,
                           ShortcutGuide.heartbeatCurrent, ShortcutGuide.heartbeatMissing] + ShortcutGuide.folderSteps
        for e in [ShortcutGuide.send, ShortcutGuide.receive] {
            s += [e.title, e.summary, e.addButton] + ShortcutGuide.controlCenterSteps(for: e)
        }
        return s
    }

    @Test func noDashesOrEmojis() {
        for text in allCopy {
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "\(text)")
            #expect(!text.unicodeScalars.contains { $0.properties.isEmojiPresentation }, "\(text)")
            #expect(text.first.map { !$0.isLowercase } ?? true, "\(text)")
            #expect(!text.contains("{"), "\(text)")
        }
    }

    @Test func heartbeatFolderGuide() {
        // the shortcut's Get File action must point at this app's Documents, shown as On My iPhone > Tetherly
        #expect(ShortcutGuide.folderSteps.count == 4)
        #expect(ShortcutGuide.folderSteps.contains { $0.contains("On My iPhone") && $0.contains("Tetherly") })
        #expect(ShortcutGuide.folderSteps.contains { $0.contains("heartbeat.txt") })
        #expect(ShortcutGuide.heartbeatCurrent.contains("heartbeat.txt"))
        #expect(ShortcutGuide.heartbeatMissing.contains("heartbeat.txt"))
        #expect(ShortcutGuide.heartbeatCurrent != ShortcutGuide.heartbeatMissing)
    }

    @Test func entries() {
        // send (iPhone to PC) is "set" with the share icon, receive is "get" with the download icon
        #expect(ShortcutGuide.send.key == .set && ShortcutGuide.send.glyph == "square.and.arrow.up")
        #expect(ShortcutGuide.receive.key == .get && ShortcutGuide.receive.glyph == "square.and.arrow.down")
        // the names of the shortcuts the links install
        #expect(ShortcutGuide.send.title == "Send Clipboard")
        #expect(ShortcutGuide.receive.title == "Get Clipboard")
    }

    @Test func controlCenterSteps() {
        for e in [ShortcutGuide.send, ShortcutGuide.receive] {
            let steps = ShortcutGuide.controlCenterSteps(for: e)
            #expect(steps.count == 4)
            #expect(steps[2].contains("Shortcut"))
            #expect(steps[3].contains(e.title))
        }
    }
}

@Suite struct UIModelShortcutLinksTests {
    @Test func decodes() throws {
        let url = "https://www.icloud.com/shortcuts/fb2d05bfc3cb47d5be94aa833d75efa4"
        let links = try #require(ShortcutLinks.decode(Data(#"{"set":"\#(url)","get":"\#(url)"}"#.utf8)))
        #expect(links.url(for: .set)?.absoluteString == url)
        #expect(links.url(for: .get)?.absoluteString == url)
        #expect(ShortcutLinks.decode(links.encoded()) == links)
    }

    @Test func keepsOneUsableLink() throws {
        let links = try #require(ShortcutLinks.decode(Data(#"{"set":"https://a.com/s","get":"http://a.com/g"}"#.utf8)))
        #expect(links.sendURL != nil && links.receiveURL == nil)
    }

    @Test func rejectsUnusable() {
        #expect(ShortcutLinks.decode(Data("nope".utf8)) == nil)
        #expect(ShortcutLinks.decode(Data(#"{"set":"","get":""}"#.utf8)) == nil)
        #expect(ShortcutLinks.decode(Data(#"{"set":"http://x.com/a","get":"javascript:1"}"#.utf8)) == nil)
        #expect(ShortcutLinks.decode(Data("{}".utf8)) == nil)
    }

    @Test func remoteURL() {
        #expect(ShortcutLinksConfig.remoteURL.absoluteString == "https://tetherly.tools/shortcuts.json")
    }
}
