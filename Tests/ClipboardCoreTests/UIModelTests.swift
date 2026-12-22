import Foundation
import Testing
@testable import ClipboardCore

@Suite struct UIModelCopyTests {
    var allCopy: [String] {
        var s: [String] = [ShortcutGuide.intro, ShortcutGuide.setupButton, ShortcutGuide.setupTitle,
                           ShortcutGuide.controlCenterTitle, ShortcutGuide.controlCenterFooter]
        s += ShortcutGuide.controlCenterSteps
        for e in [ShortcutGuide.send, ShortcutGuide.receive] { s += [e.title, e.summary] }
        return s
    }

    @Test func noDashesOrEmojis() {
        for text in allCopy {
            #expect(!text.contains("\u{2014}") && !text.contains("\u{2013}"), "\(text)")
            #expect(!text.unicodeScalars.contains { $0.properties.isEmojiPresentation }, "\(text)")
            #expect(text.first.map { !$0.isLowercase } ?? true, "\(text)")
        }
    }

    @Test func controlCenterSteps() {
        #expect(ShortcutGuide.send.glyph == "square.and.arrow.up")
        #expect(ShortcutGuide.receive.glyph == "square.and.arrow.down")
        // the titles must match the App Intents titles in Sources/Tetherly/ClipboardIntents.swift
        #expect(ShortcutGuide.send.title == "Set Clipboard")
        #expect(ShortcutGuide.receive.title == "Get Clipboard")
        let steps = ShortcutGuide.controlCenterSteps
        #expect(steps.count == 5)
        #expect(steps[3].contains("Get Clipboard") && steps[4].contains("Set Clipboard"))
    }
}
