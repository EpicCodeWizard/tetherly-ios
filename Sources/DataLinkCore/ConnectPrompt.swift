import Foundation

/// When the full-screen "Connect to your PC" prompt shows. Leaving the foreground for a moment
/// (the app switcher, a system sheet such as the Bluetooth pairing request, a trip to the
/// background) must never bring it up. It shows only when all of these hold:
/// - the app is active and has been for `activeFor` without a break;
/// - no PC session has been up (or coming up) for `unlinkedFor`, counted from the later of the
///   link going away and the app becoming active again;
/// - no Bluetooth pairing or bring-up is under way (for at most `pairingLimit`: a PC that stays
///   connected over Bluetooth without a session does not hide the prompt for ever);
/// - the reconnect grace after returning from the background (`returnGrace`) is over: sockets
///   iOS reclaimed while suspended take a moment to come back.
/// Any move away from active hides it at once. Times are seconds on one monotonic clock.
public struct ConnectPromptGate: Equatable, Sendable {
    public var activeFor: TimeInterval
    public var unlinkedFor: TimeInterval
    public var returnGrace: TimeInterval
    public var pairingLimit: TimeInterval

    /// active without a break since (nil: not active)
    public private(set) var activeSince: TimeInterval?
    /// nothing up since (nil: a session is up or coming up)
    public private(set) var unlinkedSince: TimeInterval?
    public private(set) var graceUntil: TimeInterval = 0
    /// a pairing or Bluetooth bring-up under way since (nil: none)
    public private(set) var pairingSince: TimeInterval?
    private var wasBackground = false

    public init(activeFor: TimeInterval = 5, unlinkedFor: TimeInterval = 5, returnGrace: TimeInterval = 10, pairingLimit: TimeInterval = 60) {
        self.activeFor = activeFor
        self.unlinkedFor = unlinkedFor
        self.returnGrace = returnGrace
        self.pairingLimit = pairingLimit
    }

    /// The scene phase: `active`, or not; `background` tells the background from inactive
    /// (the app switcher, a system sheet).
    public mutating func scene(active: Bool, background: Bool = false, at now: TimeInterval) {
        if active {
            guard activeSince == nil else { return }
            activeSince = now
            // the link's absence counts again from here, not from before the trip away
            if let u = unlinkedSince { unlinkedSince = max(u, now) }
            if wasBackground { graceUntil = max(graceUntil, now + returnGrace) }
            wasBackground = false
        } else {
            activeSince = nil
            if background { wasBackground = true }
        }
    }

    /// The data link's state: `unlinked` when no session is up and none is coming up.
    public mutating func link(unlinked: Bool, at now: TimeInterval) {
        if !unlinked {
            unlinkedSince = nil
        } else if unlinkedSince == nil {
            unlinkedSince = now
        }
    }

    /// A Bluetooth pairing or bring-up is under way (a PC is connected over Bluetooth but no
    /// session is up yet).
    public mutating func pairing(_ on: Bool, at now: TimeInterval) {
        if on {
            if pairingSince == nil { pairingSince = now }
        } else if pairingSince != nil {
            // the absence counts from the pairing's end
            pairingSince = nil
            if let u = unlinkedSince { unlinkedSince = max(u, now) }
        }
    }

    /// The earliest time the prompt can show from the inputs so far (nil: an input must change).
    private func earliest() -> TimeInterval? {
        guard let a = activeSince, let u = unlinkedSince else { return nil }
        var t = max(a + activeFor, u + unlinkedFor, graceUntil)
        if let p = pairingSince { t = max(t, p + pairingLimit) }
        return t
    }

    public func shows(at now: TimeInterval) -> Bool {
        guard let t = earliest() else { return false }
        return now >= t
    }

    /// When `shows` can next turn true without another input (nil: only an input can change it).
    /// The caller checks again then.
    public func nextCheck(at now: TimeInterval) -> TimeInterval? {
        guard let t = earliest(), t > now else { return nil }
        return t
    }
}
