import Photos
import SwiftUI
import UIKit
import Common

/// Photos as a portal feature: the PC browses the library, pulls thumbnails and originals, and
/// saves files into it, over the data link's "photos" service.
@MainActor
public final class PhotosModule: FeatureModule {
    public static let shared = PhotosModule()

    public let id = "photos"
    public private(set) var isRunning = false

    private init() {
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
            }
        }
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        PhotosServer.shared.setEnabled(false)
    }

    public func scenePhaseChanged(_ phase: ScenePhase) {}
}
