import Common
import DataLink
import Foundation
import Observation

/// Holds the silent audio keep-alive (`.engine`) while a PC session is up after setup, so the app
/// keeps serving the PC in the background. Status holds it too once the PC confirms setup; this
/// covers the gap before that, including a background relaunch. A drop keeps it for
/// `releaseAfter` so a link moving between transports never lets go.
@MainActor
final class LinkKeepAlive {
    static let shared = LinkKeepAlive()
    static let owner = "datalink"
    static let releaseAfter: TimeInterval = 30

    private var started = false
    private var held = false
    private var release: DispatchWorkItem?

    func start() {
        guard !started else { return }
        started = true
        follow()
    }

    private var wanted: Bool { Setup.shared.done && DataLink.shared.sessionCount > 0 }

    private func follow() {
        let want = withObservationTracking {
            wanted
        } onChange: {
            DispatchQueue.main.async { MainActor.assumeIsolated { LinkKeepAlive.shared.follow() } }
        }
        apply(want)
    }

    private func apply(_ want: Bool) {
        if want {
            release?.cancel()
            release = nil
            guard !held else { return }
            held = true
            KeepAlive.shared.acquire(Self.owner, .engine)
            DataLink.lifecycle("keep-alive held for the PC link")
        } else if held, release == nil {
            let w = DispatchWorkItem {
                MainActor.assumeIsolated {
                    let s = LinkKeepAlive.shared
                    s.release = nil
                    guard s.held, !s.wanted else { return }
                    s.held = false
                    KeepAlive.shared.release(Self.owner)
                    DataLink.lifecycle("keep-alive released: no PC link for \(Int(Self.releaseAfter)) s")
                }
            }
            release = w
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.releaseAfter, execute: w)
        }
    }
}
