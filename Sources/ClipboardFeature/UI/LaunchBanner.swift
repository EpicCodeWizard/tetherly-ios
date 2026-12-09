import SwiftUI
import ClipBridgeKit

/// A shortcut launch: the route and the newest run id before the URL was handled.
struct LaunchContext: Equatable {
    var route: LaunchRoute
    var baselineRunID: Int
}

struct LaunchBanner: View {
    let context: LaunchContext
    let dismiss: () -> Void
    @EnvironmentObject private var runtime: AppRuntime

    /// The run started by this launch, once it is recorded. Never shown for clipbridge://start.
    private var newRun: RunRecord? {
        guard context.route != .start,
              let latest = runtime.recentRuns.max(by: { $0.id < $1.id }),
              latest.id > context.baselineRunID else { return nil }
        return latest
    }

    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial).ignoresSafeArea()
            VStack(spacing: 16) {
                icon
                Text(newRun.map(StatusText.runStatus) ?? context.route.headline)
                    .font(.largeTitle.bold())
                    .multilineTextAlignment(.center)
                if let run = newRun, !StatusText.isFailure(run) {
                    Text(StatusText.runDetails(run))
                        .foregroundStyle(.secondary)
                }
                Text(AppSuspender.isAvailable ? "Done closes ClipBridge. Tap anywhere else to open it."
                                              : LaunchRoute.swipeBack)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button("Done", action: done)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 8)
            }
            .padding(32)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: dismiss)  // anywhere but Done: show the app itself
    }

    /// Closes to the Home Screen like a swipe up, keeping ClipBridge running; the banner is cleared afterwards
    /// so opening the app later shows the app, not this card.
    private func done() {
        if AppSuspender.suspend() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6, execute: dismiss)
        } else {
            dismiss()
        }
    }

    @ViewBuilder private var icon: some View {
        if let run = newRun, StatusText.isFailure(run) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56)).foregroundStyle(.orange)
        } else if context.route == .start || newRun != nil {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56)).foregroundStyle(.green)
        } else {
            ProgressView().controlSize(.large)
        }
    }
}
