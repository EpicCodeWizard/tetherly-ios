import AVFoundation
import AVKit
import L10n
import SwiftUI
import UIKit

/// The app's single background keep-alive (UIBackgroundModes: audio), held per owner: `.engine`
/// is a silent mixable AVAudioEngine, `.card` a PiP status card. While Camera runs its own PiP
/// the card yields, so iOS sees one candidate.
@MainActor
public final class KeepAlive: NSObject {
    public static let shared = KeepAlive()

    public enum Need: Hashable, Sendable { case engine, card }

    public let cardView = CardLayerView()

    private var holders: [String: Set<Need>] = [:]
    private var statuses: [String: String] = [:]
    private var pipYielders: Set<String> = []
    private var engineObservers: [UUID: (Bool) -> Void] = [:]

    /// Dropped when not wanted, so no RemoteIO unit exists while the microphone owns the session.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var observers: [NSObjectProtocol] = []
    private var pip: AVPictureInPictureController?
    private var timer: Timer?
    /// Lets route changes and foreground returns skip setActive(true), a synchronous audio server call.
    private var sessionActive = false
    private var cardFrame: (line: String, buffer: CVPixelBuffer, format: CMVideoFormatDescription)?

    /// Longest IO buffer iOS grants (it clamps the request), used while no other app plays audio.
    static let quietIOBuffer = 0.1
    /// iOS default (1024 frames at 48 kHz), so another app's audio buffer is not stretched.
    static let sharedIOBuffer = 0.0213

    override private init() {
        super.init()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        // back in the app: the PiP card has nothing to keep alive, so it goes away
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let pip = self?.pip, pip.isPictureInPictureActive { pip.stopPictureInPicture() }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: .main) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                self?.sessionActive = false
                if raw == AVAudioSession.InterruptionType.ended.rawValue {
                    // Restart regardless of shouldResume: nothing audible is ever played.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.apply() }
                } else {
                    self?.report()
                }
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuildEngine() }
        })
        // Another app started or stopped audio: pick the IO buffer that does not stretch theirs.
        observers.append(center.addObserver(forName: AVAudioSession.silenceSecondaryAudioHintNotification, object: session, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, (note.object as? AVAudioEngine) === self.engine else { return }
                self.apply()
            }
        })
        AudioSessionPolicy.shared.onChange = { [weak self] in
            // A holder may have reconfigured or deactivated the session meanwhile.
            MainActor.assumeIsolated {
                self?.sessionActive = false
                self?.apply()
            }
        }
    }


    public func acquire(_ owner: String, _ need: Need) {
        holders[owner, default: []].insert(need)
        apply()
    }

    public func release(_ owner: String) {
        holders[owner] = nil
        statuses[owner] = nil
        pipYielders.remove(owner)
        apply()
    }

    public func setStatus(_ owner: String, _ text: String) {
        guard statuses[owner] != text else { return }
        statuses[owner] = text
        renderCard()
    }

    /// While yielded, the card does not start PiP automatically (another feature owns PiP).
    public func yieldPiP(_ owner: String, _ yield: Bool) {
        if yield { pipYielders.insert(owner) } else { pipYielders.remove(owner) }
        pip?.canStartPictureInPictureAutomaticallyFromInline = cardWanted && pipYielders.isEmpty
    }

    public var isEngineRunning: Bool { (engine?.isRunning ?? false) && (player?.isPlaying ?? false) }
    public var isHeld: Bool { !holders.isEmpty }
    public var summary: String {
        let names = holders.keys.sorted().joined(separator: ", ")
        return names.isEmpty ? "Off" : "On for \(names)"
    }

    @discardableResult
    public func observeEngine(_ handler: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        engineObservers[id] = handler
        handler(isEngineRunning)
        return id
    }

    public func removeObserver(_ id: UUID) { engineObservers[id] = nil }


    private var engineWanted: Bool { holders.values.contains { $0.contains(.engine) } }
    /// No PiP while the setup screen is up: the card is for the running app after setup.
    private var setupShowing = false
    private var cardWanted: Bool { !setupShowing && holders.values.contains { $0.contains(.card) } }

    /// Setup's screen came up (true) or setup completed (false). Holders keep their claims; the
    /// card starts once setup is done if one still wants it.
    public func setSetupShowing(_ on: Bool) {
        guard setupShowing != on else { return }
        setupShowing = on
        apply()
    }

    private func apply() {
        let policy = AudioSessionPolicy.shared
        let needSession = engineWanted || cardWanted
        policy.setKeepAliveNeedsSession(needSession)
        if !needSession { sessionActive = false }
        if needSession && policy.isFree { configureSession() }
        if engineWanted && policy.engineAllowed {
            startEngine()
        } else {
            dropEngine()
        }
        if cardWanted { startCard() } else { stopCard() }
        report()
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        // Both are mixable playback; the card needs .moviePlayback, the engine runs in either.
        // The mode only ever moves up to .moviePlayback: dropping back to .default when the card
        // went (Files' drive channels closing and reopening) made a mode change each time, which
        // iOS sends to an AirPlay receiver (POST /audioMode) and answers with a route change and
        // the volume HUD.
        let mode: AVAudioSession.Mode = cardWanted || session.mode == .moviePlayback ? .moviePlayback : .default
        // re-setting an unchanged category on every route change fought the mirror's audio capture
        var changed = false
        if session.category != .playback || session.mode != mode || session.categoryOptions != [.mixWithOthers] {
            try? session.setCategory(.playback, mode: mode, options: [.mixWithOthers])
            changed = true
        }
        AudioSessionPolicy.shared.setKeepAliveIOBuffer(
            session.secondaryAudioShouldBeSilencedHint ? Self.sharedIOBuffer : Self.quietIOBuffer)
        if changed || !sessionActive {
            sessionActive = (try? session.setActive(true)) != nil
        }
    }

    private func startEngine() {
        if isEngineRunning { return }
        let engine = self.engine ?? AVAudioEngine()
        let player = self.player ?? AVAudioPlayerNode()
        self.engine = engine
        self.player = player
        do {
            if !engine.attachedNodes.contains(player) { engine.attach(player) }
            // mono at the hardware rate: no sample rate conversion per render cycle
            let hw = engine.outputNode.outputFormat(forBus: 0).sampleRate
            let format = AVAudioFormat(standardFormatWithSampleRate: hw > 0 ? hw : 48_000, channels: 1)!
            engine.disconnectNodeOutput(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0
            // One second of silence, looped: the player wraps once a second, not ten times.
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate)) else { return }
            buffer.frameLength = buffer.frameCapacity
            if let channels = buffer.floatChannelData {
                channels[0].update(repeating: 0, count: Int(buffer.frameLength))
            }
            engine.prepare()
            do {
                try engine.start()
            } catch {
                // The session may have been deactivated behind our back: activate and try once more.
                guard AudioSessionPolicy.shared.isFree else { throw error }
                sessionActive = false
                configureSession()
                try engine.start()
            }
            player.stop()
            player.scheduleBuffer(buffer, at: nil, options: .loops, completionHandler: nil)
            player.play()
        } catch {
            NSLog("Tetherly keep-alive: engine start failed %ld", (error as NSError).code)
        }
    }

    private func dropEngine() {
        guard engine != nil || player != nil else { return }
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
    }

    private func rebuildEngine() {
        dropEngine()
        sessionActive = false
        apply()
    }

    private func report() {
        let running = isEngineRunning
        for handler in engineObservers.values { handler(running) }
    }


    private func startCard() {
        if let pip {
            pip.canStartPictureInPictureAutomaticallyFromInline = pipYielders.isEmpty
            if timer == nil { startTimer() }
            return
        }
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: cardView.displayLayer,
                                                                 playbackDelegate: self)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.canStartPictureInPictureAutomaticallyFromInline = pipYielders.isEmpty // swipe home -> PiP
        controller.requiresLinearPlayback = true
        pip = controller
        renderCard()
        startTimer()
    }

    private func startTimer() {
        // a fresh frame keeps the layer live
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderCard() }
        }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .default)
        timer = t
    }

    private func stopCard() {
        timer?.invalidate()
        timer = nil
        cardFrame = nil
        guard let pip else { return }
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        if pip.isPictureInPictureActive { pip.stopPictureInPicture() }
    }

    private var cardLine: String {
        let lines = statuses.keys.sorted().compactMap { statuses[$0] }
        return lines.isEmpty ? L("app.keepAliveCard.waiting") : lines.joined(separator: ", ")
    }

    private func renderCard() {
        guard pip != nil else { return }
        let line = cardLine
        if let frame = cardFrame, frame.line == line {
            enqueueCard(frame.buffer, frame.format)
            return
        }
        let w = 480, h = 270
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                      kCVPixelBufferCGBitmapContextCompatibilityKey: true]
        var buffer: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs as CFDictionary,
                                  &buffer) == kCVReturnSuccess, let pb = buffer else { return }
        CVPixelBufferLockBaseAddress(pb, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                               bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.setFillColor(UIColor(red: 0.08, green: 0.10, blue: 0.14, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.translateBy(x: 0, y: CGFloat(h)) // UIKit text draws top-down
            ctx.scaleBy(x: 1, y: -1)
            UIGraphicsPushContext(ctx)
            ("Tetherly" as NSString).draw(at: CGPoint(x: 32, y: 84), withAttributes: [
                .font: UIFont.systemFont(ofSize: 44, weight: .semibold), .foregroundColor: UIColor.white])
            (line as NSString).draw(in: CGRect(x: 32, y: 150, width: w - 64, height: 100), withAttributes: [
                .font: UIFont.systemFont(ofSize: 28), .foregroundColor: UIColor(white: 0.75, alpha: 1)])
            UIGraphicsPopContext()
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pb, formatDescriptionOut: &format)
        guard let format else { return }
        cardFrame = (line, pb, format)
        enqueueCard(pb, format)
    }

    /// The same pixel buffer can be sent again: nothing draws into it after it is first sent.
    private func enqueueCard(_ pb: CVPixelBuffer, _ format: CMVideoFormatDescription) {
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pb, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = cardView.displayLayer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        renderer.enqueue(sample)
    }
}

extension KeepAlive: AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    // Live content: infinite range, never paused, no seeking.
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {}
    nonisolated public func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
    }
    nonisolated public func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { false }
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController,
                                                       didTransitionToRenderSize newRenderSize: CMVideoDimensions) {}
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                                       completion: @escaping () -> Void) {
        completion()
    }
    nonisolated public func pictureInPictureController(_ c: AVPictureInPictureController,
                                                       restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(true)
    }
}

public final class CardLayerView: UIView {
    override public class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    public var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
}
