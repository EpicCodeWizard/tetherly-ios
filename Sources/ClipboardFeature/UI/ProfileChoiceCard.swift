import SwiftUI
import ClipboardCore
import L10n

/// Brief prompt shown when more than one saved network reaches the PC. The current pick is already in use,
/// so ignoring it is fine: it hides itself after a few seconds in the foreground.
struct ProfileChoiceCard: View {
    let options: [PairingProfile]
    @EnvironmentObject private var runtime: AppRuntime
    @Environment(\.scenePhase) private var scenePhase
    @State private var secondsLeft = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L("clipboard.profileChoice.title"))
                .font(.headline)
            Text(L("clipboard.profileChoice.countdown", ["seconds": "\(secondsLeft)"]))
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ForEach(options) { profile in
                Button {
                    runtime.selectProfile(profile.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                            Text("\(profile.record.host):\(profile.record.port)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if profile.id == runtime.activeProfileID {
                            Image(systemName: "checkmark.circle.fill")
                        }
                    }
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(16)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(radius: 12, y: 4)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .task(id: scenePhase) {
            // counts down only while the app is on screen
            guard scenePhase == .active else { return }
            while secondsLeft > 0 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                secondsLeft -= 1
            }
            runtime.profileChoice = nil
        }
    }
}
