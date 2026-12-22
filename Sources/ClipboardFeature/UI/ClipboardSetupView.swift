import SwiftUI
import ClipboardCore
import L10n

/// Setup Clipboard Sync: Get Clipboard as a Control Center control, Set Clipboard as a shortcut.
public struct ClipboardSetupSheet: View {
    @Environment(\.dismiss) private var dismiss

    public init() {}

    public var body: some View {
        NavigationStack {
            List { ClipboardSetupSections() }
                .navigationTitle(ShortcutGuide.setupTitle)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(L("common.done")) { dismiss() }
                    }
                }
        }
    }
}

struct ClipboardSetupSections: View {
    private let entries = [ShortcutGuide.receive, ShortcutGuide.send]

    var body: some View {
        Section {
            Text(ShortcutGuide.intro)
            ForEach(entries, id: \.title) { entry in
                HStack(spacing: 12) {
                    ActionIcon(glyph: entry.glyph)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title).font(.headline)
                        Text(entry.summary).font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 2)
            }
        }

        Section {
            StepList(steps: ShortcutGuide.controlCenterSteps)
        } header: {
            Text(ShortcutGuide.controlCenterTitle)
        } footer: {
            Text(ShortcutGuide.controlCenterFooter)
        }

        Section {
            StepList(steps: ShortcutGuide.sendShortcutSteps)
        } header: {
            Text(ShortcutGuide.sendShortcutTitle)
        } footer: {
            Text(ShortcutGuide.sendShortcutFooter)
        }
    }
}

struct StepList: View {
    let steps: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("\(index + 1).").monospacedDigit().foregroundStyle(.secondary)
                    Text(step)
                }
                .font(.subheadline)
            }
        }
        .padding(.vertical, 2)
    }
}

/// The action's symbol, as its control shows it.
private struct ActionIcon: View {
    let glyph: String

    var body: some View {
        Image(systemName: glyph)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 36, height: 36)
            .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .accessibilityHidden(true)
    }
}
