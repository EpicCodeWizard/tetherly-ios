import Foundation

/// Whether the PC's mouse wants the iPhone's pointer (the "Turn on AssistiveTouch" modal).
/// A link moving to another transport ends the PC's `assistive` channel and opens a new one a
/// moment later, so the last channel ending only starts `dropGrace`; the want goes if no new
/// channel speaks before it runs out. A `remote` line settles it at once. Times are seconds on
/// one monotonic clock.
public struct AssistivePointerGate: Equatable, Sendable {
    public var dropGrace: TimeInterval

    public private(set) var wanted = false
    /// "Not now": hidden until the next remote control session or the PC asks again
    public private(set) var dismissed = false
    /// when the last channel ended (nil: a channel is up, or nothing was wanted)
    public private(set) var lostAt: TimeInterval?

    public init(dropGrace: TimeInterval = 4) {
        self.dropGrace = dropGrace
    }

    /// The PC's `remote` line: its keyboard and mouse are connected with the mouse on, or not.
    public mutating func remote(_ on: Bool) {
        lostAt = nil
        // a new session asks again after "Not now"; the same session over a new link does not
        if on && !wanted { dismissed = false }
        wanted = on
    }

    /// The PC's `show` line: ask again, even after "Not now".
    public mutating func show() {
        lostAt = nil
        dismissed = false
        wanted = true
    }

    public mutating func notNow() { dismissed = true }

    /// The last `assistive` channel ended. A grace already running keeps its start.
    public mutating func lastChannelEnded(at now: TimeInterval) {
        guard wanted, lostAt == nil else { return }
        lostAt = now
    }

    /// Applies a grace that has run out; true when `wanted` changed.
    @discardableResult
    public mutating func tick(at now: TimeInterval) -> Bool {
        guard let t = lostAt, now >= t + dropGrace else { return false }
        lostAt = nil
        let was = wanted
        wanted = false
        return was
    }

    /// When the running grace runs out (nil: none runs).
    public func nextCheck(at now: TimeInterval) -> TimeInterval? {
        guard let t = lostAt else { return nil }
        return max(now, t + dropGrace)
    }
}
