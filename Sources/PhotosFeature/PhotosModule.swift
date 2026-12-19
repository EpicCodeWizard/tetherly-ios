import Observation
import Photos
import SwiftUI
import UIKit
import TetherlyKit
import L10n

/// Photos as a portal feature: the PC browses the library, pulls thumbnails and originals, and
/// saves files into it, over the data link's "photos" service.
@MainActor
public final class PhotosModule: FeatureModule {
    public static let shared = PhotosModule()

    public let id = "photos"
    public var title: String { L("photos.title") }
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
        case .notDetermined: return .attention(L("photos.status.waitingAccess"))
        default: return .attention(L("photos.status.allowAccess"))
        }
        return model.pcCount > 0 ? .connected(L("common.pcConnected")) : .running(L("common.waitingForPC"))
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
                        Text(model.pcCount > 0 ? L("common.pcConnected") : L("common.waitingForPC"))
                    }
                    LabeledContent(L("photos.libraryAccess"), value: accessLabel)
                }
                Section {
                    Text(L("photos.about"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if model.access == "denied" {
                    Button(L("common.openSettings")) { SystemSettings.open() }
                }
            }
            .navigationTitle(L("photos.title"))
        }
    }

    private var accessLabel: String {
        switch model.access {
        case "full": return L("photos.access.all")
        case "limited": return L("photos.access.selected")
        case "not_determined": return L("photos.access.notAsked")
        default: return L("photos.access.off")
        }
    }
}
