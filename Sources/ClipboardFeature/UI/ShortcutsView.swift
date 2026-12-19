import SwiftUI
import UIKit
import ClipBridgeKit
import L10n

struct ShortcutsView: View {
    @StateObject private var store = ShortcutLinksStore()
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(ShortcutGuide.intro)
                    Text(AppHealth.howItWorks).foregroundStyle(.secondary)
                }

                shortcutSection(ShortcutGuide.send, url: store.links.sendURL)
                shortcutSection(ShortcutGuide.receive, url: store.links.receiveURL)

                Section {
                    Text(ShortcutGuide.fasterSummary)
                    StepList(steps: ShortcutGuide.fasterSteps)
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text(Heartbeat.isFresh() ? ShortcutGuide.heartbeatCurrent : ShortcutGuide.heartbeatMissing)
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } header: {
                    Text(ShortcutGuide.fasterTitle)
                }

                Section {
                    Text(ShortcutGuide.pasteSummary)
                    StepList(steps: ShortcutGuide.pasteSteps)
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    } label: {
                        Label(ShortcutGuide.pasteButton, systemImage: "gearshape")
                    }
                } header: {
                    Text(ShortcutGuide.pasteTitle)
                }
            }
            .navigationTitle(L("shortcuts.navTitle"))
            .task { await store.refresh() }
            .refreshable { await store.refresh() }
        }
    }

    private func shortcutSection(_ entry: ShortcutGuide.Entry, url: URL?) -> some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title).font(.headline)
                    Text(entry.summary).font(.subheadline).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: entry.glyph)
            }
            Button {
                if let url { openURL(url) }
            } label: {
                Label(entry.addButton, systemImage: "plus.circle.fill")
            }
            .disabled(url == nil)
            if url == nil {
                Text(ShortcutGuide.linksNotSet).font(.footnote).foregroundStyle(.secondary)
            }
            DisclosureGroup(L("shortcuts.addToControlCenter")) {
                StepList(steps: ShortcutGuide.controlCenterSteps(for: entry))
            }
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
