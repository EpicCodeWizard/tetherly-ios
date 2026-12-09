import Foundation
import os

/// Features this iOS version does not have. The baseline is iOS 17.0 (see COMPATIBILITY.md);
/// each entry names the version that adds it. Keep in step with the #available checks.
public enum OSFeatures {
    public struct Missing: Sendable {
        public let feature: String
        public let needs: String
        /// What this phone does instead, nil when the feature is simply absent.
        public var fallback: String? = nil
    }

    public static let missing: [Missing] = {
        var out: [Missing] = []
        if #unavailable(iOS 17.4) {
            out.append(Missing(feature: "Camera hardware encoder check", needs: "iOS 17.4",
                               fallback: "Reads the encoder ID and the encoder list instead"))
        }
        if #unavailable(iOS 18.0) {
            out.append(Missing(feature: "Camera in the background (Picture in Picture)", needs: "iOS 18",
                               fallback: "Pauses while you are in another app and resumes when you come back"))
            out.append(Missing(feature: "Camera auto frame rate and background replacement readout", needs: "iOS 18"))
            out.append(Missing(feature: "Camera enhanced cinematic stabilization", needs: "iOS 18"))
        }
        if #unavailable(iOS 18.2) {
            out.append(Missing(feature: "Microphone echo-cancelled input", needs: "iOS 18.2",
                               fallback: "Uses the voice-call processor instead, with a little more delay"))
        }
        return out
    }()

    public static var systemVersion: String { ProcessInfo.processInfo.operatingSystemVersionString }

    /// Logs once at launch; nothing is disabled here, the features check their own versions.
    public static func logOnce() {
        let log = Logger(subsystem: "com.epiccodewizard.tetherly", category: "compat")
        if missing.isEmpty {
            log.notice("compat: \(systemVersion, privacy: .public), every feature available")
        } else {
            for m in missing {
                log.notice("compat: \(systemVersion, privacy: .public) lacks \(m.feature, privacy: .public) (needs \(m.needs, privacy: .public))\(m.fallback.map { "; fallback: " + $0 } ?? "", privacy: .public)")
            }
        }
    }
}
