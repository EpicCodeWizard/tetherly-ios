import SwiftUI
import ClipboardCore
import L10n

struct RootView: View {
    @Binding var launch: LaunchContext?
    @EnvironmentObject private var runtime: AppRuntime

    var body: some View {
        TabView {
            HomeView()
                .tabItem { Label(L("clipboard.tabs.home"), systemImage: "arrow.left.arrow.right") }
            ShortcutsView()
                .tabItem { Label(L("clipboard.tabs.shortcuts"), systemImage: "square.stack.3d.up") }
            SettingsView()
                .tabItem { Label(L("clipboard.tabs.settings"), systemImage: "gearshape") }
            DiagnosticsView()
                .tabItem { Label(L("clipboard.tabs.diagnostics"), systemImage: "list.bullet.rectangle") }
        }
        .overlay(alignment: .top) {
            if let options = runtime.profileChoice, options.count > 1, launch == nil {
                ProfileChoiceCard(options: options)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .overlay {
            if let context = launch {
                LaunchBanner(context: context) { launch = nil }
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: launch)
        .animation(.easeInOut(duration: 0.25), value: runtime.profileChoice)
    }
}
