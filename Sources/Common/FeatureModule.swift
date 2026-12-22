import SwiftUI
import UIKit

/// The contract between the portal and each feature. Nothing runs until `start()`; `stop()`
/// stops what it can without changing wire behaviour.
@MainActor
public protocol FeatureModule: AnyObject {
    /// Stable key, used for the persisted switch (`tetherly.feature.<id>.on`).
    var id: String { get }
    var isRunning: Bool { get }

    func start()
    func stop()
    /// Scene phase changes, only while running.
    func scenePhaseChanged(_ phase: ScenePhase)
    /// URLs this feature handles.
    func accepts(_ url: URL) -> Bool
    /// Only called while running.
    func handle(_ url: URL) -> Bool
    /// Must stay in the visible hierarchy while running (a PiP source); hosted by the portal.
    var pipSourceView: UIView? { get }
}

public extension FeatureModule {
    var pipSourceView: UIView? { nil }
    func accepts(_ url: URL) -> Bool { false }
    func handle(_ url: URL) -> Bool { false }
}

/// Hosts a shared UIView. Moved, not copied: the last host made or updated owns it, since PiP
/// needs one layer always on screen.
public struct HostedView: UIViewRepresentable {
    let view: UIView
    /// A change makes SwiftUI call updateUIView, which takes the view back.
    let token: Int
    public init(_ view: UIView, token: Int = 0) {
        self.view = view
        self.token = token
    }

    public func makeUIView(context: Context) -> FillContainer {
        let container = FillContainer()
        container.isUserInteractionEnabled = false
        container.clipsToBounds = true
        adopt(into: container)
        return container
    }

    public func updateUIView(_ container: FillContainer, context: Context) {
        if view.superview !== container { adopt(into: container) }
    }

    private func adopt(into container: FillContainer) {
        view.removeFromSuperview()
        container.addSubview(view)
        container.setNeedsLayout()
    }

    /// The child may come back from a host that rotated it.
    public final class FillContainer: UIView {
        override public func layoutSubviews() {
            super.layoutSubviews()
            for child in subviews {
                child.transform = .identity
                child.frame = bounds
            }
        }
    }
}
