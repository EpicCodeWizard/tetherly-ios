import SwiftUI
import UIKit

// not the entry point (the portal in Sources/Tetherly is); kept for reference
struct ContinuityMicrophoneApp: App {
    init() {
        // no touch delay, so Settings buttons dim the moment they are touched
        UIScrollView.appearance().delaysContentTouches = false
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
