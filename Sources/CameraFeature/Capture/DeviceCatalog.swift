import AVFoundation
import CamerafySettings

struct FrameRate: Hashable, Sendable {
    let value: Int64
    let timescale: Int32

    var fps: Double { Double(timescale) / Double(value) }
    var duration: CMTime { CMTime(value: value, timescale: timescale) }
    var label: String { value == 1 ? "\(timescale)" : String(format: "%.3f", fps) }

    static let standard: [FrameRate] = [
        FrameRate(value: 1001, timescale: 24000), FrameRate(value: 1, timescale: 24),
        FrameRate(value: 1, timescale: 25), FrameRate(value: 1001, timescale: 30000),
        FrameRate(value: 1, timescale: 30), FrameRate(value: 1, timescale: 50),
        FrameRate(value: 1001, timescale: 60000), FrameRate(value: 1, timescale: 60),
        FrameRate(value: 1, timescale: 120), FrameRate(value: 1, timescale: 240),
    ]
}

struct FormatInfo: Identifiable, Hashable, Sendable {
    let index: Int
    let width: Int32
    let height: Int32
    let subtype: OSType
    let frameRateRanges: [ClosedRange<Double>]
    let isHDRSupported: Bool
    let colorSpaces: [String]
    let isMultiCamSupported: Bool
    let minISO: Float
    let maxISO: Float
    let minExposure: Double
    let maxExposure: Double
    let fieldOfView: Float
    let maxZoom: Double
    let stabilizationModes: [String]
    let isGlobalToneMappingSupported: Bool
    let isCenterStageSupported: Bool
    let isBinned: Bool
    let isAutoFrameRateSupported: Bool?

    var id: Int { index }
    var resolution: String { "\(width)×\(height)" }
    var maxFPS: Double { frameRateRanges.map(\.upperBound).max() ?? 0 }
    /// Every standard rate the format supports; above 60 fps asks first.
    var frameRates: [FrameRate] { FrameRate.standard.filter { supports($0) } }
    /// What defaults and automatic picks choose from.
    var safeFrameRates: [FrameRate] { frameRates.filter { $0.fps <= FrameRateLimits.safeFPS + 0.01 } }

    func streamRefusal(_ rate: FrameRate) -> String? { StreamLimits.refusal(width: width, height: height, fps: rate.fps) }

    func streamWarning(_ rate: FrameRate) -> String? { StreamLimits.warning(width: width, height: height, fps: rate.fps) }

    func supports(_ rate: FrameRate) -> Bool {
        frameRateRanges.contains { $0.lowerBound - 0.001 <= rate.fps && rate.fps <= $0.upperBound + 0.001 }
    }

    var summary: String {
        let ranges = frameRateRanges.map { "\(fmt($0.lowerBound))-\(fmt($0.upperBound))" }.joined(separator: ",")
        var flags: [String] = []
        if isBinned { flags.append("binned") }
        if isHDRSupported { flags.append("HDR") }
        if isMultiCamSupported { flags.append("MC") }
        return "#\(index) \(resolution) \(subtype.fourCC) \(ranges)fps \(flags.joined(separator: " "))"
    }
}

struct DeviceInfo: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let typeName: String
    let position: String
    let formats: [FormatInfo]
    let isLowLightBoostSupported: Bool
    let isSmoothAutoFocusSupported: Bool
    let hasTorch: Bool
    let focusModes: [String]
    let exposureModes: [String]
    let switchOverZoomFactors: [Double]
    let constituents: [String]
}

enum DeviceCatalog {
    /// Every camera the PC's picker can offer; the default stays the back wide-angle camera.
    static let deviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera, .builtInTrueDepthCamera,
        .builtInDualWideCamera, .builtInDualCamera, .builtInTripleCamera,
    ]
    // Not offered (depth only). Probed so the report records it as absent.
    static let absentTypes: [(AVCaptureDevice.DeviceType, String)] = [
        (.builtInLiDARDepthCamera, "LiDAR depth"),
    ]
    static let typeNames: [AVCaptureDevice.DeviceType: String] = [
        .builtInWideAngleCamera: "wide", .builtInUltraWideCamera: "ultra wide", .builtInTelephotoCamera: "telephoto",
        .builtInTrueDepthCamera: "TrueDepth", .builtInDualWideCamera: "dual wide", .builtInDualCamera: "dual (wide+tele)",
        .builtInTripleCamera: "triple",
    ]

    static func probe() -> (devices: [DeviceInfo], absent: [String]) {
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes, mediaType: .video, position: .unspecified
        ).devices
        let foundTypes = Set(found.map(\.deviceType))
        let unexpected = AVCaptureDevice.DiscoverySession(
            deviceTypes: absentTypes.map(\.0), mediaType: .video, position: .unspecified
        ).devices.map(\.deviceType)
        let absent = deviceTypes.filter { !foundTypes.contains($0) }.map { typeNames[$0] ?? $0.rawValue }
            + absentTypes.filter { !unexpected.contains($0.0) }.map(\.1)
        return (found.map(describe), absent)
    }

    /// Only the camera the first apply uses; the full probe follows.
    static func probeDefault() -> DeviceInfo? {
        let d = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.DiscoverySession(deviceTypes: deviceTypes, mediaType: .video, position: .unspecified).devices.first
        return d.map(describe)
    }

    static func describe(_ d: AVCaptureDevice) -> DeviceInfo {
        let focus: [(AVCaptureDevice.FocusMode, String)] = [
            (.locked, "locked"), (.autoFocus, "auto"), (.continuousAutoFocus, "continuous"),
        ]
        let exposure: [(AVCaptureDevice.ExposureMode, String)] = [
            (.locked, "locked"), (.autoExpose, "auto"), (.continuousAutoExposure, "continuous"), (.custom, "custom"),
        ]
        return DeviceInfo(
            id: d.uniqueID,
            name: d.localizedName,
            typeName: d.deviceType.rawValue.replacingOccurrences(of: "AVCaptureDeviceTypeBuiltIn", with: ""),
            position: d.position == .front ? "front" : d.position == .back ? "back" : "unspecified",
            formats: d.formats.enumerated().map { describe($0.element, index: $0.offset) },
            isLowLightBoostSupported: d.isLowLightBoostSupported,
            isSmoothAutoFocusSupported: d.isSmoothAutoFocusSupported,
            hasTorch: d.hasTorch,
            focusModes: focus.filter { d.isFocusModeSupported($0.0) }.map(\.1),
            exposureModes: exposure.filter { d.isExposureModeSupported($0.0) }.map(\.1),
            switchOverZoomFactors: d.virtualDeviceSwitchOverVideoZoomFactors.map(\.doubleValue),
            constituents: d.constituentDevices.map(\.localizedName)
        )
    }

    static func describe(_ f: AVCaptureDevice.Format, index: Int) -> FormatInfo {
        let dims = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        var stab: [(AVCaptureVideoStabilizationMode, String)] = [
            (.standard, "standard"), (.cinematic, "cinematic"), (.cinematicExtended, "cinematicExtended"),
            (.previewOptimized, "previewOptimized"), (.auto, "auto"),
        ]
        var autoFR: Bool?
        if #available(iOS 18.0, *) {
            stab.append((.cinematicExtendedEnhanced, "cinematicExtendedEnhanced"))
            autoFR = f.isAutoVideoFrameRateSupported
        }
        return FormatInfo(
            index: index,
            width: dims.width,
            height: dims.height,
            subtype: CMFormatDescriptionGetMediaSubType(f.formatDescription),
            frameRateRanges: f.videoSupportedFrameRateRanges.map { $0.minFrameRate...$0.maxFrameRate },
            isHDRSupported: f.isVideoHDRSupported,
            colorSpaces: f.supportedColorSpaces.map(\.name),
            isMultiCamSupported: f.isMultiCamSupported,
            minISO: f.minISO,
            maxISO: f.maxISO,
            minExposure: f.minExposureDuration.seconds,
            maxExposure: f.maxExposureDuration.seconds,
            fieldOfView: f.videoFieldOfView,
            maxZoom: Double(f.videoMaxZoomFactor),
            stabilizationModes: stab.filter { f.isVideoStabilizationModeSupported($0.0) }.map(\.1),
            isGlobalToneMappingSupported: f.isGlobalToneMappingSupported,
            isCenterStageSupported: f.isCenterStageSupported,
            isBinned: f.isVideoBinned,
            isAutoFrameRateSupported: autoFR
        )
    }

    static func defaultSelection(_ devices: [DeviceInfo]) -> CaptureSelection? {
        let device = devices.first { $0.typeName == "WideAngleCamera" && $0.position == "back" } ?? devices.first
        guard let device, !device.formats.isEmpty else { return nil }
        let sixty = FrameRate(value: 1, timescale: 60)
        // not set = non-binned; binned cut ISP latency by 8.9 ms
        let binned = SettingsEngine.shared.bool("dev.preferBinned") ?? false
        let candidates = device.formats.filter {
            $0.width == 1920 && $0.height == 1080 && $0.subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && $0.supports(sixty)
        }
        let format = candidates.first { $0.isBinned == binned } ?? candidates.first ?? device.formats.last!
        let rate = format.supports(sixty) ? sixty : (format.safeFrameRates.last ?? FrameRate(value: 1, timescale: 30))
        return CaptureSelection(deviceID: device.id, formatIndex: format.index, frameRate: rate, pixelFormat: format.subtype)
    }

    static func lowLatencySelection(_ devices: [DeviceInfo], deviceID: String?) -> CaptureSelection? {
        let device = deviceID.flatMap { id in devices.first { $0.id == id } }
            ?? devices.first { $0.typeName == "WideAngleCamera" && $0.position == "back" } ?? devices.first
        guard let device else { return nil }
        let sixty = FrameRate(value: 1, timescale: 60)
        let candidates = device.formats.filter {
            $0.width == 1920 && $0.height == 1080 && $0.subtype == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange && $0.supports(sixty)
        }
        guard let format = candidates.first(where: \.isBinned) ?? candidates.first else { return defaultSelection(devices) }
        return CaptureSelection(deviceID: device.id, formatIndex: format.index, frameRate: sixty, pixelFormat: format.subtype)
    }

    static func report(devices: [DeviceInfo], absent: [String], pixelFormats: [OSType]) -> String {
        var out = ["# camerafy device report", ""]
        out.append("Output pixel formats: " + pixelFormats.map(\.fourCC).joined(separator: " "))
        out.append("Device types probed and absent: " + absent.joined(separator: ", "))
        for d in devices {
            out.append("")
            out.append("## \(d.name) [\(d.typeName), \(d.position)]")
            out.append("lowLightBoost=\(d.isLowLightBoostSupported) smoothAF=\(d.isSmoothAutoFocusSupported) torch=\(d.hasTorch)")
            out.append("focus=\(d.focusModes) exposure=\(d.exposureModes)")
            if !d.constituents.isEmpty {
                out.append("constituents=\(d.constituents) switchOverZoom=\(d.switchOverZoomFactors)")
            }
            for f in d.formats {
                out.append(f.summary)
                out.append(
                    "   iso \(fmt(Double(f.minISO)))-\(fmt(Double(f.maxISO))) exp \(shutter(f.minExposure))-\(shutter(f.maxExposure))"
                        + " fov \(fmt(Double(f.fieldOfView))) zoom≤\(fmt(f.maxZoom)) cs=\(f.colorSpaces)"
                        + " stab=\(f.stabilizationModes) gtm=\(f.isGlobalToneMappingSupported)"
                        + " centerStage=\(f.isCenterStageSupported) autoFR=\(f.isAutoFrameRateSupported.map(String.init) ?? "n/a")"
                )
            }
        }
        return out.joined(separator: "\n")
    }
}

extension AVCaptureColorSpace {
    var name: String {
        switch self {
        case .sRGB: "sRGB"
        case .P3_D65: "P3_D65"
        case .HLG_BT2020: "HLG_BT2020"
        case .appleLog: "appleLog"
        default: "colorSpace(\(rawValue))"
        }
    }
}

extension AVCaptureVideoStabilizationMode {
    var name: String {
        switch self {
        case .off: "off"
        case .standard: "standard"
        case .cinematic: "cinematic"
        case .cinematicExtended: "cinematicExtended"
        case .previewOptimized: "previewOptimized"
        case .auto: "auto"
        default: "mode(\(rawValue))"
        }
    }
}

extension OSType {
    var fourCC: String {
        let bytes = [24, 16, 8, 0].map { UInt8((self >> $0) & 0xFF) }
        return String(decoding: bytes, as: UTF8.self)
    }
}

func fmt(_ v: Double) -> String {
    v == v.rounded() ? String(Int(v)) : String(format: "%.3g", v)
}

func shutter(_ seconds: Double) -> String {
    seconds > 0 && seconds < 0.5 ? "1/\(Int((1 / seconds).rounded()))" : String(format: "%.2fs", seconds)
}
