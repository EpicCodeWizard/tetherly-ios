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

@main
struct TetherlyApp: App {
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
            RootView(portal: portal)
                .onOpenURL { portal.open($0) }
                .onAppear {
                    ConnectivityMonitor.shared.start()
                    // screen mirroring is Apple's own USB screen capture, not this app: the
                    // service carries no bytes, it only lets the layer report screen as
                    // available (refused on Bluetooth) so the PC can gate on it
                    DataLink.shared.register("screen", highBandwidth: true) { channel in channel.close() }
                    Setup.shared.register()
                    AssistiveTouch.shared.register()
                    // the data layer on 47140 next to the probe's light listener on 47130
                    DataLink.shared.start()
                    // a cold start from the setup code may have opened it before the link started
                    if Setup.shared.active && !Setup.shared.wired { DataLink.shared.enableBluetooth() }
                    DataLink.shared.scenePhase(active: phase == .active, background: phase == .background)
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
