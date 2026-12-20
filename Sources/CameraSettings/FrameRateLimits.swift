import Foundation

/// Frame rates up to `maxFPS` can be chosen; anything above `safeFPS` asks first (see Risks).
public enum FrameRateLimits {
    /// The highest rate known to stream without trouble on this phone, and the default.
    public static let safeFPS = 60.0
    /// The highest standard rate the camera offers.
    public static let maxFPS = 240.0

    public static let frameRateIDs: Set<String> = ["enc.expectedFrameRate", "dev.frameRateOverride", "vt.ExpectedFrameRate"]
}
