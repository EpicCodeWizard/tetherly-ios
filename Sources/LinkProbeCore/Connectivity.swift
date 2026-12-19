import Foundation

/// Which coordination channel a PC session came over.
public enum CoordKind: String, Sendable {
    case cable
    case bluetooth
    /// a `_probe` channel of the data link (any of its transports, Wi-Fi included)
    case datalink
}

/// The phone's own view for the connectivity prompt. iOS has no public API that says a USB host
/// is attached, so "wired" is a cable coordination session open now or the battery charging
/// (both are events, so an unplug shows at once). "bluetooth" counts as possible unless the radio is known to
/// be off: the PC may connect at any time and the phone cannot tell a paired, idle PC from none.
/// "wifi" is one revalidate of the stored profile links, made only when an evaluation runs.
public struct PhoneConnectivityFacts: Equatable, Sendable {
    public var cableOpen = false
    public var cableLastSeen: Date?
    /// The battery is charging or full: the only public hint of a cable. It may be a wall charger,
    /// so it only keeps the hard prompt away; a false hard prompt would lock the whole app.
    public var charging = false
    /// nil: not known yet (counts as on)
    public var bluetoothPoweredOn: Bool?
    public var bluetoothSubscribed = false
    public var bluetoothLastSeen: Date?
    public var wifiLink = false

    public init() {}
}

public enum PhoneConnectivity {
    /// A Bluetooth session that ended this long ago still counts as "seen recently".
    public static let recent: TimeInterval = 120

    public static func wired(_ f: PhoneConnectivityFacts, now: Date) -> Bool {
        f.cableOpen || f.charging
    }

    public static func bluetooth(_ f: PhoneConnectivityFacts, now: Date) -> Bool {
        if f.bluetoothSubscribed || (f.bluetoothLastSeen.map { now.timeIntervalSince($0) < recent } ?? false) { return true }
        return f.bluetoothPoweredOn != false
    }

    /// The unskippable "Pair over Bluetooth or plug in the cable": nothing reaches the PC.
    /// iOS shows only this prompt; the soft ones are the desktop's.
    public static func hard(_ f: PhoneConnectivityFacts, now: Date) -> Bool {
        !wired(f, now: now) && !bluetooth(f, now: now) && !f.wifiLink
    }
}
