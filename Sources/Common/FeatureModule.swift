import Combine
import L10n
import SwiftUI
import UIKit

public enum FeatureStatus: Equatable, Sendable {
    case stopped
    case starting(String)
    case running(String)
    case connected(String)
    /// Running, but the user has to do something (finish setup, grant a permission).
    case attention(String)
    case error(String)

    public var text: String {
        switch self {
        case .stopped: return L("app.featureStatus.stopped")
        case .starting(let s), .running(let s), .connected(let s), .attention(let s), .error(let s): return s
        }
    }
}

@MainActor
public final class StatusFeed {
    private let subject = CurrentValueSubject<FeatureStatus, Never>(.stopped)
    public init() {}
    public var publisher: AnyPublisher<FeatureStatus, Never> { subject.removeDuplicates().eraseToAnyPublisher() }
    public var value: FeatureStatus { subject.value }
    public func send(_ status: FeatureStatus) {
        if subject.value != status { subject.send(status) }
    }
}

/// The contract between the portal and each feature. Nothing runs until `start()`; `stop()`
/// stops what it can without changing wire behaviour.
@MainActor
public protocol FeatureModule: AnyObject {
    /// Stable key, used for the persisted switch (`tetherly.feature.<id>.on`).
    var id: String { get }
    var title: String { get }
    var systemImage: String { get }
    /// The original app was portrait only.
    var portraitOnly: Bool { get }
    var isRunning: Bool { get }
    var feed: StatusFeed { get }

    func start()
    func stop()
    /// Called on every change the portal sees and once a second in the foreground.
    func currentStatus() -> FeatureStatus
    /// Scene phase changes, only while running.
    func scenePhaseChanged(_ phase: ScenePhase)
    /// URLs this feature handles.
    func accepts(_ url: URL) -> Bool
    /// Only called while running. true brings the feature's screen up.
    func handle(_ url: URL) -> Bool
    func makeRootView() -> AnyView
    /// Must stay in the visible hierarchy while running (a PiP source); hosted by the portal.
    var pipSourceView: UIView? { get }
}

public extension FeatureModule {
    var statusPublisher: AnyPublisher<FeatureStatus, Never> { feed.publisher }
    func refreshStatus() { feed.send(isRunning ? currentStatus() : .stopped) }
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
