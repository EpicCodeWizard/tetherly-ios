import SwiftUI
import ClipBridgeKit

// not the entry point (the portal in Sources/Tetherly is); kept for reference
struct ClipBridgeApp: App {
    @StateObject private var runtime = AppRuntime.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var launch: LaunchContext?

    var body: some Scene {
        WindowGroup {
            RootView(launch: $launch)
                .environmentObject(runtime)
                .onAppear { runtime.start() }
                .onOpenURL { url in
                    let route = LaunchRoute(url: url)
                    let baseline = runtime.recentRuns.map(\.id).max() ?? Int.min
                    runtime.handle(url: url)
                    // clipbridge://start goes straight back to the Home Screen, so it gets no card
                    if route.fromShortcut && route != .start {
                        launch = LaunchContext(route: route, baselineRunID: baseline)
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active: runtime.start()
            case .background: launch = nil
            default: break
            }
        }
    }
}
