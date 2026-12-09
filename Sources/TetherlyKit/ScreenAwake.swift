import UIKit

/// Sole owner of `isIdleTimerDisabled`: the screen stays awake while any feature wants it.
/// Direct writes let Files' disconnect lock the screen under a live camera stream.
@MainActor
public final class ScreenAwake {
    public static let shared = ScreenAwake()

    private var owners: Set<String> = []

    private init() {}

    public func set(_ owner: String, _ awake: Bool) {
        if awake { owners.insert(owner) } else { owners.remove(owner) }
        let want = !owners.isEmpty
        if UIApplication.shared.isIdleTimerDisabled != want {
            UIApplication.shared.isIdleTimerDisabled = want
        }
    }

    public func wants(_ owner: String) -> Bool { owners.contains(owner) }
    public var isAwake: Bool { !owners.isEmpty }
}
