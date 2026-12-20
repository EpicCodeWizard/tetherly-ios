import SwiftUI
import ClipboardCore
import L10n

struct ShortcutsView: View {
    var body: some View {
        NavigationStack {
            List {
                ClipboardSetupSections()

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
            }
            .navigationTitle(L("shortcuts.navTitle"))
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
