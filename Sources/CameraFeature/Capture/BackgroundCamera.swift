import AVFoundation
import AVKit
import CameraRuntime
import CameraSettings
import SwiftUI
import Common
import UIKit
import VideoToolbox
import os

private let log = Logger(subsystem: "com.tetherly.dev", category: "camera.background")

/// Keeps the camera streaming while the user is in other apps (iOS 18+).
@MainActor
final class BackgroundCamera: NSObject {
    /// Preview and PiP source. Created once; must be on screen with frames flowing when the app is left.
    let previewView = SampleBufferView()
    /// Thread-safe sink the capture delegate feeds (videoQueue).
    let renderer: PreviewRenderer

    private(set) var pip: AVPictureInPictureController?  // must be strongly held
    private(set) var pipActive = false
    private(set) var pipPossible = false
    private(set) var audioActive = false
    private(set) var audioError: String?
    private var usingForeignSession = false
    private var keepAlive: SilentAudioKeepAlive?
    private var possibleObservation: NSKeyValueObservation?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var trackedDeviceID: String?
    private var observers: [NSObjectProtocol] = []
    var onChange: (() -> Void)?

    var mixWithOthers: Bool { SettingsEngine.shared.bool("app.audioMixWithOthers") ?? false }
    var keepAliveEnabled: Bool { SettingsEngine.shared.bool("app.silentKeepalive") ?? false }
    private var appliedMix: Bool?
    private var appliedAudioSignature = ""
    private var audioSignature: String {
        let s = SettingsEngine.shared
        return ["app.audioSession", "app.audioMixWithOthers", "app.audioDefaultToSpeaker", "app.audioAllowBluetoothA2DP", "app.audioAllowBluetoothHFP"]
            .map { s.value($0)?.description ?? "-" }.joined(separator: "|")
    }

    func applySettings() {
        if audioSignature != appliedAudioSignature {
            if SettingsEngine.shared.string("app.audioSession") == nil, audioActive {
                AudioSessionPolicy.shared.release(CameraModule.audioOwner)
                if AudioSessionPolicy.shared.mayDeactivate(CameraModule.audioOwner) {
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }
                bootCheckpoint("background: audio session deactivated (app.audioSession not set)")
            }
            activateAudio()
        }
        updateKeepAlive()
        if let pip {
            pip.canStartPictureInPictureAutomaticallyFromInline = SettingsEngine.shared.bool("app.pipAutoStart") ?? false
            applyControlsStyle(pip)
        }
        renderer.divisor = max(1, SettingsEngine.shared.int("app.previewDivisor") ?? 1)
        renderer.direct = SettingsEngine.shared.bool("app.previewDirect") ?? false
        onChange?()
    }

    private func applyControlsStyle(_ controller: AVPictureInPictureController) {
        guard SettingsEngine.shared.bool("app.pipHideControls") == true else { return }
        guard controller.responds(to: NSSelectorFromString("setControlsStyle:")) else {
            SettingsEngine.shared.record("app.pipHideControls", "controlsStyle not available on this iOS")
            return
        }
        let err = cf_objc_try { controller.setValue(1, forKey: "controlsStyle") }
        SettingsEngine.shared.record("app.pipHideControls", err)
    }

    override init() {
        renderer = PreviewRenderer(layer: previewView.displayLayer)
        super.init()
        previewView.backgroundColor = .black
        previewView.displayLayer.videoGravity = .resizeAspect
        previewView.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            self.previewOnScreen = visible
        }
    }

    /// Parked in the 2x2 pt slot it gets a few frames a second: every queued frame holds a camera buffer.
    private var previewOnScreen = false {
        didSet { updatePreviewRate() }
    }

    private func updatePreviewRate() {
        let full = previewOnScreen || pipActive
        if renderer.fullRate != full {
            renderer.fullRate = full
            bootCheckpoint("background: preview feed \(full ? "every frame" : "reduced") (on screen \(previewOnScreen), PiP \(pipActive))")
        }
    }

    // MARK: Setup

    func start() {
        activateAudio()
        setUpPiP()
        updateKeepAlive()
        installObservers()
        renderer.divisor = max(1, SettingsEngine.shared.int("app.previewDivisor") ?? 1)
        renderer.direct = SettingsEngine.shared.bool("app.previewDirect") ?? false
    }

    func activateAudio() {
        let settings = SettingsEngine.shared
        appliedAudioSignature = audioSignature
        // app.audioSession not set: never touch AVAudioSession
        guard let choice = settings.string("app.audioSession") else {
            audioActive = false
            usingForeignSession = false
            audioError = nil
            appliedMix = mixWithOthers
            bootCheckpoint("background: audio session untouched (app.audioSession not set)")
            onChange?()
            return
        }
        let s = AVAudioSession.sharedInstance()
        if AudioSessionPolicy.shared.exclusivelyHeld(byOtherThan: CameraModule.audioOwner) {
            audioActive = true
            audioError = nil
            usingForeignSession = true
            bootCheckpoint("background: audio session held by the microphone; using it as is")
            onChange?()
            return
        }
        usingForeignSession = false
        AudioSessionPolicy.shared.claim(CameraModule.audioOwner, .category)
        let parts = choice.split(separator: ".").map(String.init)
        let category: AVAudioSession.Category = ["playAndRecord": .playAndRecord, "playback": .playback, "ambient": .ambient][parts.first ?? ""] ?? .playAndRecord
        let mode: AVAudioSession.Mode = ["videoChat": .videoChat, "moviePlayback": .moviePlayback][parts.count > 1 ? parts[1] : ""] ?? .default
        var options: AVAudioSession.CategoryOptions = []
        if mixWithOthers { options.insert(.mixWithOthers) }
        if category == .playAndRecord {
            // speaker unless turned off: play-and-record otherwise routes sound to the earpiece
            if settings.bool("app.audioDefaultToSpeaker") != false { options.insert(.defaultToSpeaker) }
            if settings.bool("app.audioAllowBluetoothA2DP") == true { options.insert(.allowBluetoothA2DP) }
            // allowBluetooth, renamed allowBluetoothHFP in the iOS 26 SDK
            if settings.bool("app.audioAllowBluetoothHFP") == true { options.insert(AVAudioSession.CategoryOptions(rawValue: 0x4)) }
        }
        do {
            try s.setCategory(category, mode: mode, options: options)
            try s.setActive(true)
            appliedMix = mixWithOthers
            audioActive = true
            audioError = nil
            settings.record("app.audioSession", nil)
            bootCheckpoint("background: audio session active (\(category.rawValue)/\(mode.rawValue), options \(options.rawValue))")
        } catch {
            settings.record("app.audioSession", error.localizedDescription)
            audioActive = false
            audioError = error.localizedDescription
            bootCheckpoint("background: audio session failed: \(error.localizedDescription)")
        }
        onChange?()
    }

    private func setUpPiP() {
        guard pip == nil else { return }
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            bootCheckpoint("background: PiP not supported on this device")
            return
        }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: previewView.displayLayer, playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = SettingsEngine.shared.bool("app.pipAutoStart") ?? false
        controller.requiresLinearPlayback = true
        applyControlsStyle(controller)
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            let possible = c.isPictureInPicturePossible
            MainActor.assumeIsolated {
                self?.pipPossible = possible
                self?.onChange?()
            }
        }
        pip = controller
        bootCheckpoint("background: PiP controller ready (auto-start from inline)")
    }

    func togglePiP() {
        guard let pip else { return }
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() } else { popOut() }
    }

    private(set) var popOutAudio = false

    /// PiP won't start without an active audio session (verified), so take one only now.
    func popOut() {
        guard let pip else { return }
        // playback (default) keeps AirPods on A2DP and other audio playing; playAndRecord is the fallback
        let preferred = SettingsEngine.shared.string("app.popOutAudio") ?? "playback"
        Task { @MainActor in
            if SettingsEngine.shared.string("app.audioSession") == nil {
                takePopOutAudio(preferred)
            }
            onChange?()
            if await startPiP(pip) { return }
            if popOutAudio, preferred == "playback" {
                bootCheckpoint("background: PiP did not start with playback; falling back to playAndRecord/videoChat")
                takePopOutAudio("playAndRecord")
                if await startPiP(pip) { return }
            }
            bootCheckpoint("background: PiP did not start (possible \(pip.isPictureInPicturePossible))")
            releasePopOutAudio()
        }
    }

    private func takePopOutAudio(_ kind: String) {
        if AudioSessionPolicy.shared.exclusivelyHeld(byOtherThan: CameraModule.audioOwner) {
            popOutAudio = true
            audioActive = true
            audioError = nil
            bootCheckpoint("background: pop-out uses the microphone's audio session")
            return
        }
        AudioSessionPolicy.shared.claim(CameraModule.audioOwner, .category)
        do {
            let s = AVAudioSession.sharedInstance()
            if kind == "playAndRecord" {
                try s.setCategory(.playAndRecord, mode: .videoChat, options: [.mixWithOthers, .allowBluetoothA2DP])
            } else {
                try s.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            }
            try s.setActive(true)
            popOutAudio = true
            audioActive = true
            audioError = nil
            bootCheckpoint("background: pop-out took a mixable \(kind) audio session for PiP (route: \(s.currentRoute.outputs.map(\.portType.rawValue).joined(separator: ",")))")
        } catch {
            audioError = error.localizedDescription
            bootCheckpoint("background: pop-out \(kind) audio session failed: \(error.localizedDescription)")
        }
    }

    /// Starts PiP and waits up to ~2 s for it to become active.
    private func startPiP(_ pip: AVPictureInPictureController) async -> Bool {
        for _ in 0..<20 where !pip.isPictureInPicturePossible { try? await Task.sleep(for: .milliseconds(50)) }
        pip.startPictureInPicture()
        for _ in 0..<20 where !pip.isPictureInPictureActive { try? await Task.sleep(for: .milliseconds(50)) }
        return pip.isPictureInPictureActive
    }

    private func releasePopOutAudio() {
        guard popOutAudio else { return }
        popOutAudio = false
        audioActive = false
        usingForeignSession = false
        if SettingsEngine.shared.string("app.audioSession") == nil {
            AudioSessionPolicy.shared.release(CameraModule.audioOwner)
        }
        // only hand it back when no other feature or the keep-alive uses it
        if AudioSessionPolicy.shared.mayDeactivate(CameraModule.audioOwner) {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
        bootCheckpoint("background: pop-out audio session released")
    }

    private func updateKeepAlive() {
        if keepAliveEnabled, keepAlive == nil {
            let k = SilentAudioKeepAlive()
            do {
                try k.start()
                keepAlive = k
                bootCheckpoint("background: silent audio keepalive running")
            } catch {
                bootCheckpoint("background: keepalive failed: \(error.localizedDescription)")
            }
        } else if !keepAliveEnabled, let k = keepAlive {
            k.stop()
            keepAlive = nil
            bootCheckpoint("background: silent audio keepalive stopped")
        }
        onChange?()
    }

    func track(deviceID: String) {
        guard deviceID != trackedDeviceID, let device = AVCaptureDevice(uniqueID: deviceID) else { return }
        trackedDeviceID = deviceID
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewView.displayLayer)
        rotationCoordinator = coordinator
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelPreview
            MainActor.assumeIsolated {
                self?.previewView.rotationDegrees = angle
            }
        }
    }

    // MARK: Interruptions

    private func installObservers() {
        guard observers.isEmpty else { return }
        // apply the camera's category now, or the session keeps the microphone's setup
        AudioSessionPolicy.shared.addObserver { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.usingForeignSession,
                      !AudioSessionPolicy.shared.exclusivelyHeld(byOtherThan: CameraModule.audioOwner) else { return }
                bootCheckpoint("background: the microphone released the audio session; applying the camera's own")
                self.activateAudio()
            }
        }
        let nc = NotificationCenter.default
        // back in the app: the camera runs in the foreground, so the pop-out closes
        observers.append(nc.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let pip = self?.pip, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            MainActor.assumeIsolated {
                if type == .began {
                    self?.audioActive = false
                    bootCheckpoint("background: audio session interrupted (call, Siri, or another app)")
                } else {
                    bootCheckpoint("background: audio interruption ended; reactivating")
                    self?.activateAudio()
                }
                self?.onChange?()
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                bootCheckpoint("background: media services were reset; rebuilding audio and PiP")
                self?.pip = nil
                self?.activateAudio()
                self?.setUpPiP()
            }
        })
    }

    var statusLine: String {
        "bg: audio \(popOutAudio ? "held for PiP" : SettingsEngine.shared.string("app.audioSession") == nil ? "untouched" : audioActive ? "on" : "OFF")\(audioError.map { " (\($0))" } ?? "") · PiP \(pipActive ? "ACTIVE" : pipPossible ? "ready" : "not ready")"
            + (keepAliveEnabled ? " · keepalive" : "")
    }
}

extension BackgroundCamera: AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion: @escaping () -> Void) {
        completion()
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in
            self.pipActive = true
            self.updatePreviewRate()
            bootCheckpoint("background: PiP started")
            self.onChange?()
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        Task { @MainActor in
            self.pipActive = false
            self.updatePreviewRate()
            bootCheckpoint("background: PiP stopped")
            self.releasePopOutAudio()
            self.onChange?()
        }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: any Error) {
        let message = error.localizedDescription
        Task { @MainActor in
            bootCheckpoint("background: PiP failed to start: \(message) (audio active \(self.audioActive), mix \(self.mixWithOthers))")
            self.onChange?()
        }
    }

    nonisolated func pictureInPictureController(_ c: AVPictureInPictureController,
                                                restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

final class SampleBufferView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    var onVisibilityChange: ((Bool) -> Void)?
    private var lastVisible: Bool?

    override func layoutSubviews() {
        super.layoutSubviews()
        reportVisibility()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        reportVisibility()
    }

    private func reportVisibility() {
        let visible = window != nil && bounds.width >= 20 && bounds.height >= 20
        guard visible != lastVisible else { return }
        lastVisible = visible
        onVisibilityChange?(visible)
    }

    var rotationDegrees: CGFloat = 0 {
        didSet { superview?.setNeedsLayout() }
    }
}

final class PreviewContainer: UIView {
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let child = subviews.first as? SampleBufferView else { return }
        let quarter = Int((child.rotationDegrees / 90).rounded()) % 2 != 0
        child.transform = .identity
        child.bounds = CGRect(origin: .zero, size: quarter ? CGSize(width: bounds.height, height: bounds.width) : bounds.size)
        child.center = CGPoint(x: bounds.midX, y: bounds.midY)
        child.transform = CGAffineTransform(rotationAngle: child.rotationDegrees * .pi / 180)
    }
}

/// Feeds the display layer, off the encode path. By default it gets a scaled copy: a layer holding
/// camera buffers starves the capture pool. app.previewDirect restores the direct feed.
final class PreviewRenderer: @unchecked Sendable {
    private let videoRenderer: AVSampleBufferVideoRenderer
    nonisolated(unsafe) var enabled = true
    nonisolated(unsafe) var divisor = 1
    /// False while parked with PiP off: every 6th frame, small copies (PiP can still auto-start).
    nonisolated(unsafe) var fullRate = true
    nonisolated(unsafe) var direct = false
    // Capture queue only.
    private var counter = 0
    private var parkedCounter = 0

    private let copyQueue = DispatchQueue(label: "com.tetherly.dev.camera.preview", qos: .userInitiated)
    private let copyBusy = OSAllocatedUnfairLock(initialState: false)
    // copyQueue only.
    private var transfer: VTPixelTransferSession?
    private var pool: CVPixelBufferPool?
    private var poolWidth = 0, poolHeight = 0
    private var format: CMVideoFormatDescription?
    private var copyFailures = 0
    private static let poolThreshold = 6

    @MainActor
    init(layer: AVSampleBufferDisplayLayer) {
        videoRenderer = layer.sampleBufferRenderer
    }

    private struct Job: @unchecked Sendable {
        let image: CVPixelBuffer
        let pts: CMTime
        let full: Bool
    }

    /// Capture queue. Never blocks: a flag check and one dispatch.
    func offer(_ sample: CMSampleBuffer) {
        guard enabled else { return }
        if divisor > 1 {
            counter += 1
            if counter % divisor != 0 { return }
        }
        if !fullRate {
            parkedCounter += 1
            if parkedCounter % 6 != 0 { return }
        }
        if !videoRenderer.isReadyForMoreMediaData { return }
        if direct {
            present(sample)
            return
        }
        guard let image = CMSampleBufferGetImageBuffer(sample) else { return }
        let claimed = copyBusy.withLock { (busy: inout Bool) -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard claimed else { return }
        let job = Job(image: image, pts: CMSampleBufferGetPresentationTimeStamp(sample), full: fullRate)
        copyQueue.async { [self] in
            let copy = scaledCopy(job.image, full: job.full)
            // The camera buffer is released here, before the layer sees anything.
            copyBusy.withLock { $0 = false }
            if let copy, let sample = makeSample(copy, pts: job.pts) { present(sample) }
        }
    }

    /// copyQueue only.
    private func scaledCopy(_ src: CVPixelBuffer, full: Bool) -> CVPixelBuffer? {
        guard let size = PreviewSizing.target(sourceWidth: CVPixelBufferGetWidth(src), sourceHeight: CVPixelBufferGetHeight(src), full: full) else { return nil }
        if transfer == nil {
            var t: VTPixelTransferSession?
            if VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &t) == noErr { transfer = t }
        }
        if pool == nil || poolWidth != size.width || poolHeight != size.height {
            let attrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: size.width,
                kCVPixelBufferHeightKey: size.height,
                kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            ]
            var p: CVPixelBufferPool?
            let poolAttrs: [CFString: Any] = [kCVPixelBufferPoolMinimumBufferCountKey: 3]
            CVPixelBufferPoolCreate(nil, poolAttrs as CFDictionary, attrs as CFDictionary, &p)
            pool = p
            poolWidth = size.width
            poolHeight = size.height
            format = nil
        }
        guard let transfer, let pool else { return failed("no pixel transfer session or pool") }
        var out: CVPixelBuffer?
        let aux: [CFString: Any] = [kCVPixelBufferPoolAllocationThresholdKey: Self.poolThreshold]
        guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux as CFDictionary, &out) == kCVReturnSuccess, let out else {
            return nil  // the layer still holds every copy: skip this preview frame
        }
        let st = VTPixelTransferSessionTransferImage(transfer, from: src, to: out)
        guard st == noErr else { return failed("transfer status \(st)") }
        CVBufferPropagateAttachments(src, out)
        copyFailures = 0
        return out
    }

    /// A transfer that keeps failing would leave the preview black: fall back to the direct feed.
    private func failed(_ why: String) -> CVPixelBuffer? {
        copyFailures += 1
        if copyFailures == 30 {
            direct = true
            bootCheckpoint("preview: scaled copy failed 30 times (\(why)); feeding the camera's frames directly")
        }
        return nil
    }

    /// copyQueue only.
    private func makeSample(_ buffer: CVPixelBuffer, pts: CMTime) -> CMSampleBuffer? {
        if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
            var f: CMVideoFormatDescription?
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &f)
            format = f
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    /// Display-immediately, so the layer never waits on a timebase. Any thread.
    private func present(_ sample: CMSampleBuffer) {
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if videoRenderer.status == .failed { videoRenderer.flush() }
        videoRenderer.enqueue(sample)
    }

    func flush() { videoRenderer.flush() }
}

/// Keeps the process and its data link sessions alive if PiP is closed; it does not keep the camera.
final class SilentAudioKeepAlive {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()

    func start() throws {
        let format = engine.outputNode.inputFormat(forBus: 0)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else { return }
        buffer.frameLength = buffer.frameCapacity  // zero-filled: silence
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.scheduleBuffer(buffer, at: nil, options: .loops)
        player.play()
    }

    func stop() {
        player.stop()
        engine.stop()
    }
}

/// SwiftUI host for the single shared preview view (it must stay the same instance for PiP).
struct SampleBufferPreview: UIViewRepresentable {
    let view: SampleBufferView

    func makeUIView(context: Context) -> PreviewContainer {
        let container = PreviewContainer()
        container.backgroundColor = .black
        container.clipsToBounds = true
        view.removeFromSuperview()
        container.addSubview(view)
        return container
    }

    func updateUIView(_ uiView: PreviewContainer, context: Context) {
        if view.superview !== uiView { uiView.addSubview(view) }
        uiView.setNeedsLayout()
    }
}
