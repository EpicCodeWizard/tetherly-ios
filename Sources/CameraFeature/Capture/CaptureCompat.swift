import AVFoundation

// AVFoundation calls newer than the iOS 17 baseline. Below their version they read as off.
extension AVCaptureDevice.Format {
    /// isAutoVideoFrameRateSupported is iOS 18.0+.
    var autoVideoFrameRateSupported: Bool {
        if #available(iOS 18.0, *) { return isAutoVideoFrameRateSupported }
        return false
    }
}

extension AVCaptureDevice {
    /// isAutoVideoFrameRateEnabled is iOS 18.0+; nil below.
    var autoVideoFrameRateEnabled: Bool? {
        if #available(iOS 18.0, *), activeFormat.isAutoVideoFrameRateSupported { return isAutoVideoFrameRateEnabled }
        return nil
    }

    /// Sets auto video frame rate when the OS and format support it. Caller holds the config lock.
    func setAutoVideoFrameRate(_ on: Bool) {
        if #available(iOS 18.0, *), activeFormat.isAutoVideoFrameRateSupported { isAutoVideoFrameRateEnabled = on }
    }

    /// isBackgroundReplacementActive is iOS 18.0+.
    var backgroundReplacementOn: Bool {
        if #available(iOS 18.0, *) { return isBackgroundReplacementActive }
        return false
    }
}
