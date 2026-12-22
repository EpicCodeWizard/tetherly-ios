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
import UIKit
import Common

@main
struct TetherlyApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var portal: Portal
    @Environment(\.scenePhase) private var phase

    /// For a background launch that brings up no scene.
    @MainActor static var sharedPortal: Portal?
    @MainActor private static var linkStarted = false

    /// Starts the data link and its services once per launch: from the first scene, or from the
    /// app delegate when iOS relaunches the app in the background for Bluetooth. False when it
    /// already ran.
    @MainActor @discardableResult static func startLink() -> Bool {
        guard !linkStarted else { return false }
        linkStarted = true
        ConnectivityMonitor.shared.start()
        // screen mirroring is Apple's own USB screen capture, not this app: the service carries
        // no bytes, it only lets the layer report screen as available (refused on Bluetooth) so
        // the PC can gate on it
        DataLink.shared.register("screen", highBandwidth: true) { channel in channel.close() }
        Setup.shared.register()
        AssistiveTouch.shared.register()
        // the data layer on 47140 next to the probe's light listener on 47130
        DataLink.shared.start()
        // a cold start from the setup code may have opened it before the link started
        if Setup.shared.active && !Setup.shared.wired { DataLink.shared.enableBluetooth() }
        LinkKeepAlive.shared.start()
        return true
    }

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
        TetherlyApp.sharedPortal = portal
    }

    var body: some Scene {
        WindowGroup {
            RootView(portal: portal)
                .onOpenURL { portal.open($0) }
                .onAppear {
                    TetherlyApp.startLink()
                    DataLink.shared.scenePhase(active: phase == .active, background: phase == .background)
                    // after a launch in the background the first scene may already be active
                    if phase == .active { DataLink.shared.appBecameActive() }
                }
                .task { await portal.launch() }
        }
        .onChange(of: phase) { _, now in
            portal.scenePhaseChanged(now)
            DataLink.shared.scenePhase(active: now == .active, background: now == .background)
            if now == .active {
                ConnectivityMonitor.shared.appBecameActive()
                DataLink.shared.appBecameActive()
            } else if now == .background {
                DataLink.shared.appEnteredBackground()
            }
        }
    }
}

/// iOS relaunches the app in the background, with no scene, for the restored Bluetooth central
/// (`BLELink.restoreID`). The manager must exist before launch ends, so the link starts here.
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let centrals = launchOptions?[.bluetoothCentrals] as? [String] ?? []
        guard !centrals.isEmpty else {
            DataLink.lifecycle("launch")
            return true
        }
        DataLink.lifecycle("launch: relaunched by iOS for Bluetooth (\(centrals.joined(separator: ", "))), state \(application.applicationState.rawValue)")
        MainActor.assumeIsolated {
            TetherlyApp.startLink()
            if let portal = TetherlyApp.sharedPortal { Task { await portal.launch() } }
            if application.applicationState == .background { DataLink.shared.appEnteredBackground() }
        }
        return true
    }
}
