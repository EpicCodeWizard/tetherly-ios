import Observation
import Photos
import SwiftUI
import UIKit
import TetherlyKit

/// Photos as a portal feature: the PC browses the library, pulls thumbnails and originals, and
/// saves files into it, over the data link's "photos" service.
@MainActor
public final class PhotosModule: FeatureModule {
    public static let shared = PhotosModule()

    public let id = "photos"
    public let title = "Photos"
    public let systemImage = "photo.on.rectangle"
    public let portraitOnly = false
    public let feed = StatusFeed()
    public private(set) var isRunning = false
    let model = PhotosModel()

    private init() {
        PhotosServer.shared.onSessionsChanged = { [weak self] n in
            MainActor.assumeIsolated {
                self?.model.pcCount = n
                self?.refreshStatus()
            }
        }
        // registered while off too, so the PC gets a clear "off" reply instead of "unknown"
        PhotosServer.shared.register()
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        PhotosServer.shared.setEnabled(true)
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            Task { @MainActor in
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                PhotosServer.shared.setEnabled(self.isRunning)
                self.model.refresh()
                self.refreshStatus()
            }
        }
        model.refresh()
        refreshStatus()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        PhotosServer.shared.setEnabled(false)
        refreshStatus()
    }

    public func currentStatus() -> FeatureStatus {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited: break
        case .notDetermined: return .attention("Waiting for Photos access")
        default: return .attention("Allow Photos access in Settings")
        }
        return model.pcCount > 0 ? .connected("PC connected") : .running("Waiting for the PC")
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {
        if phase == .active {
            model.refresh()
            refreshStatus()
        }
    }

    public func makeRootView() -> AnyView {
        AnyView(PhotosView(model: model))
    }
}

@MainActor @Observable
final class PhotosModel {
    var pcCount = 0
    var access = Library.accessText

    func refresh() { access = Library.accessText }
}

struct PhotosView: View {
    let model: PhotosModel

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Image(systemName: model.pcCount > 0 ? "checkmark.circle.fill" : "cable.connector")
                            .foregroundStyle(model.pcCount > 0 ? .green : .secondary)
                        Text(model.pcCount > 0 ? "PC connected" : "Waiting for the PC")
                    }
                    LabeledContent("Library access", value: accessLabel)
                }
                Section {
                    Text("Browse, download and upload photos from Tetherly on the PC. Works over the cable, Wi-Fi and Bluetooth; Bluetooth is slow for full-size files.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if model.access == "denied" {
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            }
            .navigationTitle("Photos")
        }
    }

    private var accessLabel: String {
        switch model.access {
        case "full": return "All photos"
        case "limited": return "Selected photos"
        case "not_determined": return "Not asked yet"
        default: return "Off"
        }
    }
}
