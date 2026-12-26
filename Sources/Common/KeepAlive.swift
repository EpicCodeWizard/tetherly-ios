import AVFoundation

/// The app's single background keep-alive (UIBackgroundModes: audio), held per owner: `.engine`
/// is a silent mixable AVAudioEngine.
@MainActor
public final class KeepAlive: NSObject {
    public static let shared = KeepAlive()

    public enum Need: Hashable, Sendable { case engine }

    private var holders: [String: Set<Need>] = [:]
    private var engineObservers: [UUID: (Bool) -> Void] = [:]

    /// Dropped when not wanted, so no RemoteIO unit exists while the microphone owns the session.
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var observers: [NSObjectProtocol] = []
    /// Lets route changes and foreground returns skip setActive(true), a synchronous audio server call.
    private var sessionActive = false

    /// Longest IO buffer iOS grants (it clamps the request), used while no other app plays audio.
    static let quietIOBuffer = 0.1
    /// iOS default (1024 frames at 48 kHz), so another app's audio buffer is not stretched.
    static let sharedIOBuffer = 0.0213

    override private init() {
        super.init()
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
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
        apply()
    }

    public var isEngineRunning: Bool { (engine?.isRunning ?? false) && (player?.isPlaying ?? false) }

    @discardableResult
    public func observeEngine(_ handler: @escaping (Bool) -> Void) -> UUID {
        let id = UUID()
        engineObservers[id] = handler
        handler(isEngineRunning)
        return id
    }

    public func removeObserver(_ id: UUID) { engineObservers[id] = nil }


    private var engineWanted: Bool { holders.values.contains { $0.contains(.engine) } }

    private func apply() {
        let policy = AudioSessionPolicy.shared
        let needSession = engineWanted
        policy.setKeepAliveNeedsSession(needSession)
        if !needSession { sessionActive = false }
        if needSession && policy.isFree { configureSession() }
        if engineWanted && policy.engineAllowed {
            startEngine()
        } else {
            dropEngine()
        }
        report()
    }

    private func configureSession() {
        let session = AVAudioSession.sharedInstance()
        // an existing .moviePlayback stays: each mode change reaches an AirPlay receiver
        // (POST /audioMode), which answers with a route change and the volume HUD
        let mode: AVAudioSession.Mode = session.mode == .moviePlayback ? .moviePlayback : .default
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
}
