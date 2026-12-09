public enum ClipBridgeProtocol {
    public static let version: UInt8 = 2
    /// Phone loopback port the PC reaches through usbmux.
    public static let wiredPort: UInt16 = 47431
    /// Phone loopback port the shortcut reaches with Get Contents of URL.
    public static let localControlPort: UInt16 = 47432
    /// STATUS_REPLY capability of a PC that keeps the wired connection open (held link).
    public static let capabilityHold = "hold"
}
