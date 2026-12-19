import AVFoundation
import CamerafySettings
import Foundation
import L10n

/// The camera, size and frame rate picked from the PC, kept across launches (UserDefaults).
struct CapturePreference: Equatable, Sendable {
    var deviceID: String
    var width: Int32
    var height: Int32
    var fps: Double

    private static let key = "camera.capturePreference"

    static func load() -> CapturePreference? {
        guard let d = UserDefaults.standard.dictionary(forKey: key),
              let id = d["device"] as? String, !id.isEmpty,
              let w = (d["width"] as? NSNumber)?.int32Value, w > 0,
              let h = (d["height"] as? NSNumber)?.int32Value, h > 0,
              let fps = (d["fps"] as? NSNumber)?.doubleValue, fps > 0
        else { return nil }
        return CapturePreference(deviceID: id, width: w, height: h, fps: fps)
    }

    func save() {
        let d: [String: Any] = ["device": deviceID, "width": Int(width), "height": Int(height), "fps": fps]
        UserDefaults.standard.set(d, forKey: Self.key)
        bootCheckpoint("capture preference: \(deviceID) \(width)x\(height)@\(fps)")
    }

    var json: [String: Any] { ["device": deviceID, "width": Int(width), "height": Int(height), "fps": fps] }

    /// The saved choice on this phone's cameras, for the first apply after launch. Never brings back
    /// by itself what asks first: above 60 fps falls to the fastest safe rate at that size, and a
    /// refused or failed format, or one above 50 Mbit/s not yet streamed fine, gives nil (the default).
    func selection(in devices: [DeviceInfo]) -> CaptureSelection? {
        guard let d = devices.first(where: { $0.id == deviceID }) else { return nil }
        let safe = FrameRateLimits.safeFPS + 0.01
        var pick = fps <= safe ? DeviceCatalog.format(d, width: width, height: height, fps: fps) : nil
        if pick == nil {
            let fallback = d.formats.filter { $0.width == width && $0.height == height }
                .compactMap { f -> (format: FormatInfo, rate: FrameRate)? in
                    guard let r = f.safeFrameRates.last(where: { $0.fps <= min(fps, safe) }) else { return nil }
                    return (f, r)
                }
                .max { $0.rate.fps < $1.rate.fps }
            if let fallback { pick = DeviceCatalog.format(d, width: width, height: height, fps: fallback.rate.fps) }
        }
        guard let pick, pick.format.streamRefusal(pick.rate) == nil else { return nil }
        let base = DeviceCatalog.baseBitRate()
        if DeviceCatalog.bitRate(width: width, height: height, fps: pick.rate.fps, base: base) > Risks.safeBitrate {
            guard case .ok? = FormatHealth.status(FormatHealth.key(width, height, pick.rate.fps)) else { return nil }
        }
        return CaptureSelection(deviceID: d.id, formatIndex: pick.format.index, frameRate: pick.rate, pixelFormat: pick.format.subtype)
    }
}

extension DeviceCatalog {
    /// One of the format's standard rates within 0.01 fps.
    static func rate(_ f: FormatInfo, fps: Double) -> FrameRate? {
        f.frameRates.first { abs($0.fps - fps) < 0.01 }
    }

    /// The format for a size and rate on one camera. The PC does not choose the pixel format:
    /// 420v first, then 420f, then the rest, and dev.preferBinned among equals.
    static func format(_ d: DeviceInfo, width: Int32, height: Int32, fps: Double) -> (format: FormatInfo, rate: FrameRate)? {
        let binned = SettingsEngine.shared.bool("dev.preferBinned") ?? false
        func rank(_ f: FormatInfo) -> Int {
            let subtype: Int
            switch f.subtype {
            case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: subtype = 0
            case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: subtype = 1
            default: subtype = 2
            }
            return subtype * 2 + (f.isBinned == binned ? 0 : 1)
        }
        var best: (format: FormatInfo, rate: FrameRate)?
        for f in d.formats where f.width == width && f.height == height {
            guard let r = rate(f, fps: fps) else { continue }
            if let b = best, rank(b.format) <= rank(f) { continue }
            best = (f, r)
        }
        return best
    }

    /// The encoder's bitrate at 1080p60 with the current settings; it scales with the pixel rate.
    static func baseBitRate() -> Double {
        Double(SettingsEngine.shared.encoderConfig().bitRate1080p60)
    }

    /// The bitrate VideoEncoder sets for this size and rate.
    static func bitRate(width: Int32, height: Int32, fps: Double, base: Double) -> Int64 {
        Int64(base * Double(width) * Double(height) * fps / (1920 * 1080 * 60))
    }

    /// What asks first: above 60 fps, a format that can wedge the encoder, or above 50 Mbit/s.
    static func rateRisk(width: Int32, height: Int32, fps: Double, base: Double) -> RiskWarning? {
        if let w = Risks.frameRate(fps) { return w }
        if let reason = StreamLimits.risk(width: width, height: height, fps: fps) {
            return RiskWarning(title: L("camera.formats.risk.title"),
                               message: L("camera.formats.risk.message", ["reason": reason]))
        }
        return Risks.bitrate(bitRate(width: width, height: height, fps: fps, base: base))
    }
}
