import AVFoundation
import Foundation

/// Who may configure the app's single AVAudioSession. Thread-safe. The microphone owns it
/// exclusively, camera sets the category for PiP, the keep-alive only when nobody holds it, and
/// nobody deactivates while another holder needs it.
public final class AudioSessionPolicy: @unchecked Sendable {
    public static let shared = AudioSessionPolicy()

    public enum Kind: Sendable {
        /// Owns category and activation; the keep-alive engine must not run (microphone).
        case exclusive
        /// Sets the category; the keep-alive engine may keep running (camera PiP).
        case category
    }

    private let lock = NSLock()
    private var holders: [String: Kind] = [:]
    private var keepAliveNeedsSession = false
    private var ioBufferBeforeKeepAlive: Double?
    /// Called on main when holders change; synchronously if the change was on main.
    public var onChange: (@Sendable () -> Void)?
    /// Called before `onChange`. Lets a holder re-apply its category once an exclusive owner lets go.
    private var observers: [@Sendable () -> Void] = []

    public func addObserver(_ observer: @escaping @Sendable () -> Void) {
        lock.lock(); observers.append(observer); lock.unlock()
    }

    public func claim(_ owner: String, _ kind: Kind) {
        lock.lock()
        let changed = holders[owner] != kind
        holders[owner] = kind
        let restore = kind == .exclusive ? ioBufferBeforeKeepAlive : nil
        if kind == .exclusive { ioBufferBeforeKeepAlive = nil }
        lock.unlock()
        // before claim returns: the exclusive owner must not inherit the keep-alive's long IO buffer
        if let restore { Self.restoreIOBuffer(restore) }
        if changed { notify() }
    }

    public func release(_ owner: String) {
        lock.lock()
        let changed = holders.removeValue(forKey: owner) != nil
        lock.unlock()
        if changed { notify() }
    }

    /// When true, `owner` must leave category and activation alone.
    public func exclusivelyHeld(byOtherThan owner: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return holders.contains { $0.key != owner && $0.value == .exclusive }
    }

    /// Nobody else holds the session and the keep-alive does not need it.
    public func mayDeactivate(_ owner: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !keepAliveNeedsSession && !holders.contains { $0.key != owner }
    }

    public var isFree: Bool {
        lock.lock(); defer { lock.unlock() }
        return holders.isEmpty
    }

    public var engineAllowed: Bool {
        lock.lock(); defer { lock.unlock() }
        return !holders.values.contains(.exclusive)
    }

    public var description: String {
        lock.lock(); defer { lock.unlock() }
        return holders.isEmpty ? "free" : holders.keys.sorted().joined(separator: ", ")
    }

    /// As long as iOS allows, so the silent engine wakes about 10 times a second (the microphone's
    /// 1 ms left it at hundreds). Only while the session is free.
    func setKeepAliveIOBuffer(_ seconds: Double) {
        let s = AVAudioSession.sharedInstance()
        let current = s.preferredIOBufferDuration
        guard abs(current - seconds) > 0.0005 else { return }
        lock.lock()
        if ioBufferBeforeKeepAlive == nil { ioBufferBeforeKeepAlive = current }
        lock.unlock()
        try? s.setPreferredIOBufferDuration(seconds)
    }

    /// 0 means nobody set one; iOS then uses its default of 1024 frames.
    private static func restoreIOBuffer(_ before: Double) {
        let s = AVAudioSession.sharedInstance()
        let value = before > 0 ? before : 1024 / max(s.sampleRate, 8000)
        try? s.setPreferredIOBufferDuration(value)
    }

    func setKeepAliveNeedsSession(_ on: Bool) {
        lock.lock(); keepAliveNeedsSession = on; lock.unlock()
    }

    private func notify() {
        lock.lock(); let listeners = observers; lock.unlock()
        let onChange = onChange
        guard onChange != nil || !listeners.isEmpty else { return }
        // listeners first: camera re-applies its category before the keep-alive starts its engine
        let run: @Sendable () -> Void = {
            for listener in listeners { listener() }
            onChange?()
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }
}
