import SwiftUI
import ClipboardCore
import L10n

/// A launch for a transfer: the route and the newest run id before the URL was handled.
struct LaunchContext: Equatable {
    var route: LaunchRoute
    var baselineRunID: Int
}

struct LaunchBanner: View {
    let context: LaunchContext
    let dismiss: () -> Void
    @EnvironmentObject private var runtime: AppRuntime

    /// The run started by this launch, once it is recorded.
    private var newRun: RunRecord? {
        guard let latest = runtime.recentRuns.max(by: { $0.id < $1.id }),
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
                Text(LaunchRoute.swipeBack)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                Button(L("common.done"), action: dismiss)
                    .buttonStyle(.borderedProminent)
                    .padding(.top, 8)
            }
            .padding(32)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: dismiss)  // anywhere but Done: show the app itself
    }

    @ViewBuilder private var icon: some View {
        if let run = newRun, StatusText.isFailure(run) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 56)).foregroundStyle(.orange)
        } else if newRun != nil {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 56)).foregroundStyle(.green)
        } else {
            ProgressView().controlSize(.large)
        }
    }
}
