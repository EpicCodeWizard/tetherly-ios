import CameraFeature
import ClipboardFeature
import ContactsFeature
import DataLink
import FilesFeature
import LinkProbe
import MicrophoneFeature
import PhotosFeature
import StatusFeature
import SwiftUI
import TetherlyKit
import UIKit

@main
struct TetherlyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var portal: Portal
    @Environment(\.scenePhase) private var phase

    init() {
        // BGTaskScheduler registrations must happen before launch finishes
        FilesModule.shared.registerBackgroundTasks()
        OSFeatures.logOnce()
        let portal = Portal(features: [
            FilesModule.shared,
            StatusModule.shared,
            ClipboardModule.shared,
            CameraModule.shared,
            MicrophoneModule.shared,
            PhotosModule.shared,
            ContactsModule.shared,
        ])
        _portal = State(initialValue: portal)
    }

    var body: some Scene {
        WindowGroup {
            PortalRoot(portal: portal)
                .onOpenURL { portal.open($0) }
                .onAppear {
                    ConnectivityMonitor.shared.start()
                    // screen mirroring is Apple's own USB screen capture, not this app: the
                    // service carries no bytes, it only lets the layer report screen as
                    // available (refused on Bluetooth) so the PC can gate on it
                    DataLink.shared.register("screen", highBandwidth: true) { channel in channel.close() }
                    // the data layer on 47140 next to the probe's light listener on 47130
                    DataLink.shared.start()
                }
                .fullScreenCover(isPresented: .constant(ConnectivityMonitor.shared.hard && phase == .active)) {
                    HardConnectPrompt()
                }
        }
        .onChange(of: phase) { _, now in
            portal.scenePhaseChanged(now)
            if now == .active {
                ConnectivityMonitor.shared.appBecameActive()
                DataLink.shared.appBecameActive()
            } else if now == .background {
                DataLink.shared.appEnteredBackground()
            }
        }
    }
}

/// Only here for the per-screen orientation lock.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLock.mask
    }
}

/// Camera, Microphone and Status were portrait-only apps; Files and the portal rotate.
@MainActor
enum OrientationLock {
    nonisolated(unsafe) static var mask: UIInterfaceOrientationMask = .allButUpsideDown

    static func set(portraitOnly: Bool) {
        let wanted: UIInterfaceOrientationMask = portraitOnly ? .portrait : .allButUpsideDown
        guard wanted != mask else { return }
        mask = wanted
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if portraitOnly {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
    }
}

/// The unskippable prompt, shown on both devices when nothing reaches the PC. It closes by
/// itself when the cable, Bluetooth or the wireless link comes back.
struct HardConnectPrompt: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "cable.connector")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)
            Text("Connect to your PC")
                .font(.title2.bold())
            Text("Pair over Bluetooth or plug in the cable.")
                .multilineTextAlignment(.center)
            Text("This closes by itself once the PC is reachable.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .interactiveDismissDisabled()
    }
}
