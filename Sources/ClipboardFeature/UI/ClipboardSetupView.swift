import SwiftUI
import ClipboardCore
import L10n

/// Setup Clipboard Sync: install the two shortcuts, add them to Control Center, pick the heartbeat folder.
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
    @StateObject private var store = ShortcutLinksStore()
    @Environment(\.openURL) private var openURL
    private let entries = [ShortcutGuide.send, ShortcutGuide.receive]

    var body: some View {
        Section {
            Text(ShortcutGuide.intro)
        }

        Section {
            ForEach(entries, id: \.title) { entry in
                let url = store.links.url(for: entry.key)
                Button {
                    // universal link: iOS hands it to Shortcuts' add screen
                    if let url { openURL(url) }
                } label: {
                    HStack(spacing: 12) {
                        ShortcutIcon(glyph: entry.glyph)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.addButton).font(.headline)
                            Text(entry.summary).font(.subheadline).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if store.state == .loading && url == nil {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.down.circle").foregroundStyle(Color.accentColor)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .foregroundStyle(.primary)
                .disabled(url == nil)
            }
            if store.state == .failed {
                Text(ShortcutGuide.linksFailed).font(.footnote).foregroundStyle(.secondary)
                Button(ShortcutGuide.retry) { Task { await store.refresh() } }
            }
        } header: {
            Text(ShortcutGuide.installTitle)
        } footer: {
            Text(ShortcutGuide.installFooter)
        }

        Section {
            StepList(steps: ShortcutGuide.controlCenterOpenSteps)
            ForEach(entries, id: \.title) { entry in
                HStack(spacing: 12) {
                    ShortcutIcon(glyph: entry.glyph)
                    Text(ShortcutGuide.controlCenterPick(for: entry)).font(.subheadline)
                }
            }
        } header: {
            Text(ShortcutGuide.controlCenterTitle)
        } footer: {
            Text(ShortcutGuide.controlCenterFooter)
        }

        Section {
            Text(ShortcutGuide.folderSummary).font(.subheadline)
            StepList(steps: ShortcutGuide.folderSteps)
            // the same check the shortcut makes: the file exists and is under 2 s old
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let fresh = Heartbeat.isFresh()
                Label(fresh ? ShortcutGuide.heartbeatCurrent : ShortcutGuide.heartbeatMissing,
                      systemImage: fresh ? "checkmark.circle.fill" : "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(fresh ? Color.green : Color.secondary)
            }
        } header: {
            Text(ShortcutGuide.folderTitle)
        }
        .task { await store.refresh() }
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

/// The shortcut's symbol, as its Control Center button shows it.
private struct ShortcutIcon: View {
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
