import Foundation
import TetherlyKit

/// The clipboard's claim on the shared keep-alive (`.engine`). The shortcut can only reach
/// 127.0.0.1:47432 while the app runs, so this is functional, not a power trick.
final class AudioKeepAlive {
    static let owner = "clipboard"
    private let onChange: @MainActor (Bool) -> Void
    private var observer: UUID?
    private var running = false

    /// `onChange` is called on the main queue with the running state.
    init(onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
    }

    var isRunning: Bool { running }

    func start() {
        MainActor.assumeIsolated {
            let shared = TetherlyKit.KeepAlive.shared
            if observer == nil {
                observer = shared.observeEngine { [weak self] on in
                    guard let self else { return }
                    self.running = on
                    MainActor.assumeIsolated { self.onChange(on) }
                }
            }
            shared.acquire(Self.owner, .engine)
            Log.info("keep-alive requested")
        }
    }

    func stop() {
        MainActor.assumeIsolated {
            let shared = TetherlyKit.KeepAlive.shared
            shared.release(Self.owner)
            if let observer { shared.removeObserver(observer) }
            observer = nil
            running = false
            onChange(false)
        }
    }
}
