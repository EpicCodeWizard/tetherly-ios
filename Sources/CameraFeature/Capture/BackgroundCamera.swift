import AVFoundation
import CameraRuntime
import CameraSettings
import SwiftUI
import Common
import UIKit
import os

private let log = Logger(subsystem: "com.tetherly.dev", category: "camera.background")

/// Keeps the camera streaming while the user is in other apps (iOS 18+).
@MainActor
final class BackgroundCamera: NSObject {
    private(set) var audioActive = false
    private(set) var audioError: String?
    private var usingForeignSession = false
    private var keepAlive: SilentAudioKeepAlive?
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
        onChange?()
    }

    // MARK: Setup

    func start() {
        activateAudio()
        updateKeepAlive()
        installObservers()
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
                bootCheckpoint("background: media services were reset; rebuilding audio")
                self?.activateAudio()
            }
        })
    }

    var statusLine: String {
        "bg: audio \(SettingsEngine.shared.string("app.audioSession") == nil ? "untouched" : audioActive ? "on" : "OFF")\(audioError.map { " (\($0))" } ?? "")"
            + (keepAliveEnabled ? " · keepalive" : "")
    }
}

/// Keeps the process and its data link sessions alive; it does not keep the camera.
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
