import Foundation

// app/docs/datalink.md is the contract; the Rust crate `datalink` is the other end.

public enum DataLinkWire {
    /// the phone's data port: 127.0.0.1 for wired (usbmux), the Wi-Fi interface for wifi
    public static let port: UInt16 = 47140
    public static let magic: [UInt8] = Array("TDL1".utf8)
    public static let version = 1
    /// per multiplexed channel and direction
    public static let initialWindow = 256 * 1024
    /// frame header: type u8, channel u32, length u32
    public static let headerSize = 9
    /// anything bigger is a broken peer, not a big message (data frames are 16 KiB at most)
    public static let maxPayload = 1 << 20
    public static let keepaliveInterval: TimeInterval = 2
    public static let missedPings = 3
}

public enum BandwidthClass: String, Sendable {
    case high, low
}

public enum TransportKind: String, Codable, CaseIterable, Sendable, Comparable {
    case wired, wifi, bluetooth

    /// 1 is best
    public var rank: Int {
        switch self {
        case .wired: return 1
        case .wifi: return 2
        case .bluetooth: return 3
        }
    }

    public var bandwidthClass: BandwidthClass { self == .bluetooth ? .low : .high }

    /// one connection per channel is possible (usbmux, TCP); BLE has only the one carrier
    public var extraStreams: Bool { self != .bluetooth }

    /// scheduler cap per data frame
    public var maxFrame: Int { self == .bluetooth ? 4 * 1024 : 16 * 1024 }

    public static func < (a: TransportKind, b: TransportKind) -> Bool { a.rank < b.rank }

    /// the best of `kinds` (wired, then wifi, then bluetooth)
    public static func best(_ kinds: some Sequence<TransportKind>) -> TransportKind? { kinds.min() }
}

public enum Priority: String, Codable, CaseIterable, Sendable {
    case realtime, interactive, bulk

    var index: Int {
        switch self {
        case .realtime: return 0
        case .interactive: return 1
        case .bulk: return 2
        }
    }
}

// MARK: - preamble

/// First bytes of every carrier and channel stream, sent by the PC.
public struct Preamble: Equatable, Sendable {
    public enum Kind: UInt8, Sendable {
        case control = 0
        case channel = 1
    }

    public static let size = 4 + 1 + 32 + 8 + 4
    public static let zeroToken = [UInt8](repeating: 0, count: 32)

    public var kind: Kind
    /// the profile's PC token (32 bytes); zeros on wired
    public var token: [UInt8]
    public var session: UInt64
    public var channel: UInt32

    public init(kind: Kind, token: [UInt8] = Preamble.zeroToken, session: UInt64 = 0, channel: UInt32 = 0) {
        precondition(token.count == 32)
        self.kind = kind; self.token = token; self.session = session; self.channel = channel
    }

    public func encoded() -> [UInt8] {
        var b = DataLinkWire.magic
        b.append(kind.rawValue)
        b.append(contentsOf: token)
        b.appendBE(session)
        b.appendBE(channel)
        return b
    }

    /// nil when `bytes` is not a preamble (wrong size, magic or kind)
    public static func parse(_ bytes: [UInt8]) -> Preamble? {
        guard bytes.count == size, Array(bytes[0..<4]) == DataLinkWire.magic, let k = Kind(rawValue: bytes[4]) else { return nil }
        return Preamble(kind: k, token: Array(bytes[5..<37]), session: bytes.readBE(at: 37), channel: bytes.readBE(at: 45))
    }
}

/// The phone's one-byte answer to a preamble.
public enum PreambleAnswer: UInt8, Sendable {
    case ok = 0
    case badToken = 1
    case unknownSession = 2
    case busy = 3
}

// MARK: - frames

public enum FrameType: UInt8, Sendable {
    case hello = 1
    case helloAck = 2
    case ping = 3
    case pong = 4
    case bye = 5
    case open = 6
    case openOk = 7
    case openErr = 8
    case data = 9
    case close = 10
    case credit = 11
    case speed = 12
    /// phone to PC: the service list changed after `hello_ack`
    case services = 13
    /// PC to phone: the transport's speed figure
    case link = 14
    /// phone to PC: its own Wi-Fi, cellular, wired and Bluetooth state, on every change
    case net = 15
    /// PC to phone: the Bluetooth link is down; the PC asks for it on its own
    case pairBluetooth = 16
    /// phone to PC: how that request goes, on every step
    case pairBluetoothState = 17
}

public struct Frame: Equatable, Sendable {
    public var type: FrameType
    public var channel: UInt32
    public var payload: [UInt8]

    public init(_ type: FrameType, channel: UInt32 = 0, payload: [UInt8] = []) {
        self.type = type; self.channel = channel; self.payload = payload
    }

    public func encoded() -> [UInt8] {
        var b: [UInt8] = []
        b.reserveCapacity(DataLinkWire.headerSize + payload.count)
        encode(into: &b)
        return b
    }

    public func encode(into b: inout [UInt8]) {
        b.append(type.rawValue)
        b.appendBE(channel)
        b.appendBE(UInt32(payload.count))
        b.append(contentsOf: payload)
    }

    public static func json<T: Encodable>(_ type: FrameType, channel: UInt32 = 0, _ value: T) -> Frame {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        return Frame(type, channel: channel, payload: Array((try? enc.encode(value)) ?? Data("{}".utf8)))
    }

    public func decode<T: Decodable>(_ t: T.Type) -> T? { try? JSONDecoder().decode(t, from: Data(payload)) }

    public static func u64(_ type: FrameType, _ v: UInt64) -> Frame {
        var p: [UInt8] = []; p.appendBE(v)
        return Frame(type, payload: p)
    }

    public static func credit(_ channel: UInt32, _ n: UInt32) -> Frame {
        var p: [UInt8] = []; p.appendBE(n)
        return Frame(.credit, channel: channel, payload: p)
    }
}

public enum FrameError: Error, Equatable {
    case tooLarge(Int)
}

/// Cuts a byte stream into frames. Unknown frame types are skipped (a newer peer).
public struct FrameDecoder {
    private var buf: [UInt8] = []
    private var head = 0

    public init() {}

    public var pending: Int { buf.count - head }

    public mutating func push(_ bytes: some Sequence<UInt8>) throws -> [Frame] {
        buf.append(contentsOf: bytes)
        var out: [Frame] = []
        while buf.count - head >= DataLinkWire.headerSize {
            let len = Int(buf.readBE(at: head + 5) as UInt32)
            guard len <= DataLinkWire.maxPayload else { throw FrameError.tooLarge(len) }
            let end = head + DataLinkWire.headerSize + len
            guard buf.count >= end else { break }
            if let t = FrameType(rawValue: buf[head]) {
                out.append(Frame(t, channel: buf.readBE(at: head + 1), payload: Array(buf[(head + DataLinkWire.headerSize)..<end])))
            }
            head = end
        }
        // compact once the consumed part dominates, so pushes stay amortised O(n)
        if head > 0 && head * 2 >= buf.count {
            buf.removeFirst(head)
            head = 0
        }
        return out
    }
}

// MARK: - control payloads

public struct Hello: Codable, Equatable, Sendable {
    public var v: Int
    public var pcID: String
    public var phoneID: String?
    public var transport: String
    public var session: UInt64

    public init(v: Int = DataLinkWire.version, pcID: String, phoneID: String? = nil, transport: String, session: UInt64) {
        self.v = v; self.pcID = pcID; self.phoneID = phoneID; self.transport = transport; self.session = session
    }

    enum CodingKeys: String, CodingKey {
        case v, transport, session
        case pcID = "pc_id"
        case phoneID = "phone_id"
    }
}

public struct HelloAck: Codable, Equatable, Sendable {
    public var v: Int
    public var phoneID: String
    public var services: [String]

    public init(v: Int = DataLinkWire.version, phoneID: String, services: [String]) {
        self.v = v; self.phoneID = phoneID; self.services = services
    }

    enum CodingKeys: String, CodingKey {
        case v, services
        case phoneID = "phone_id"
    }
}

/// Frame 13: the phone's whole service list, as in `hello_ack`.
public struct ServiceList: Codable, Equatable, Sendable {
    public var services: [String]
    public init(services: [String]) { self.services = services }
}

/// Frame 14: what the PC rates the session's transport at.
public struct LinkFigure: Codable, Equatable, Sendable {
    public var bytesPerSec: UInt64
    /// false: the PC's saved figure or class guess, before this transport's speed test
    public var measured: Bool

    public init(bytesPerSec: UInt64, measured: Bool) { self.bytesPerSec = bytesPerSec; self.measured = measured }

    enum CodingKeys: String, CodingKey {
        case measured
        case bytesPerSec = "bytes_per_sec"
    }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        bytesPerSec = try c.decode(UInt64.self, forKey: .bytesPerSec)
        measured = (try? c.decode(Bool.self, forKey: .measured)) ?? false
    }
}

/// Frame 15: which of the phone's own interfaces are there. The PC runs the workflow of what
/// changed (`wired`: the cable one, `bluetooth`, `ble`, `bleCentral` or `bleSeq`: the Bluetooth
/// one, `wifi`, `cellular` or `wifiNet`: the Wi-Fi one), and drops its wifi transports at once
/// when `wifi` goes false.
public struct PhoneNet: Codable, Equatable, Sendable {
    public var wifi: Bool
    public var cellular: Bool
    /// a wired network interface (Ethernet adapter); the USB cable itself is the wired transport
    public var wired: Bool
    /// Bluetooth powered on with the data side enabled
    public var bluetooth: Bool
    /// the Wi-Fi network's IPv4 subnet ("192.168.1.0/24"), so a move to another Wi-Fi is a change
    /// too; nil without a Wi-Fi address (and left out of the frame then)
    public var wifiNet: String?
    /// the Bluetooth manager's state: on, off, resetting, unauthorized, unsupported, unknown
    public var ble: String?
    /// a PC is subscribed to the Tetherly service (coordination or data)
    public var bleCentral: Bool?
    /// bumped on every Bluetooth change (state, a PC subscribing or leaving), so the PC never
    /// misses one between two reports that look alike
    public var bleSeq: UInt64?
    /// the app is in front (a short trip to Settings keeps it listening; see `listening`)
    public var foreground: Bool?
    /// the app's listeners are live; false once it is in the background past its keep-alive and
    /// iOS suspends it: the PC holds its probe until this turns true again
    public var listening: Bool?
    /// the Wi-Fi network's public IPv4 (STUN over Wi-Fi): with `wifiNet` the network's identity,
    /// since two networks often share a subnet; nil when it did not answer
    public var wifiId: String?

    public init(wifi: Bool = false, cellular: Bool = false, wired: Bool = false, bluetooth: Bool = false, wifiNet: String? = nil,
                ble: String? = nil, bleCentral: Bool? = nil, bleSeq: UInt64? = nil, foreground: Bool? = nil, listening: Bool? = nil) {
        self.wifi = wifi; self.cellular = cellular; self.wired = wired; self.bluetooth = bluetooth; self.wifiNet = wifiNet
        self.ble = ble; self.bleCentral = bleCentral; self.bleSeq = bleSeq
        self.foreground = foreground; self.listening = listening
    }

    enum CodingKeys: String, CodingKey { case wifi, cellular, wired, bluetooth, wifiNet = "wifi_net", ble, bleCentral = "ble_central", bleSeq = "ble_seq", foreground, listening, wifiId = "wifi_id" }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        wifi = (try? c.decode(Bool.self, forKey: .wifi)) ?? false
        cellular = (try? c.decode(Bool.self, forKey: .cellular)) ?? false
        wired = (try? c.decode(Bool.self, forKey: .wired)) ?? false
        bluetooth = (try? c.decode(Bool.self, forKey: .bluetooth)) ?? false
        wifiNet = try? c.decodeIfPresent(String.self, forKey: .wifiNet)
        ble = try? c.decodeIfPresent(String.self, forKey: .ble)
        bleCentral = try? c.decodeIfPresent(Bool.self, forKey: .bleCentral)
        bleSeq = try? c.decodeIfPresent(UInt64.self, forKey: .bleSeq)
        foreground = try? c.decodeIfPresent(Bool.self, forKey: .foreground)
        listening = try? c.decodeIfPresent(Bool.self, forKey: .listening)
        wifiId = try? c.decodeIfPresent(String.self, forKey: .wifiId)
    }
}

/// The speed of the transport under a channel: the PC's `link` figure, else this phone's own
/// speed test of it, else the class default (the PC's guesses).
public struct LinkSpeed: Equatable, Sendable {
    public var bytesPerSecond: Double
    public var bandwidthClass: BandwidthClass
    public var measured: Bool

    public init(bytesPerSecond: Double, bandwidthClass: BandwidthClass, measured: Bool) {
        self.bytesPerSecond = bytesPerSecond; self.bandwidthClass = bandwidthClass; self.measured = measured
    }

    public static func classDefault(_ k: TransportKind) -> LinkSpeed {
        let b: Double
        switch k {
        case .wired: b = 30_000_000
        case .wifi: b = 5_000_000
        case .bluetooth: b = 20_000
        }
        return LinkSpeed(bytesPerSecond: b, bandwidthClass: k.bandwidthClass, measured: false)
    }

    /// Seconds `bytes` take at this speed.
    public func seconds(for bytes: UInt64) -> Double { Double(bytes) / max(1, bytesPerSecond) }
}

/// Frame 16: the PC asks for the Bluetooth link, on its own while that link is down (sent over
/// the cable or Wi-Fi, the last link that worked). Turn Bluetooth on (ask the user), then
/// connect the Bluetooth link; pair with the PC's setup service (0xFFF0, writing `token`) only
/// when `pair` says the PC has no bond and opened its pairing window.
public struct PairBluetoothRequest: Codable, Equatable, Sendable {
    public var seq: UInt64
    public var pair: Bool
    /// the setup service's code (32 hex digits); empty when `pair` is false
    public var token: String
    public var pcName: String

    public init(seq: UInt64, pair: Bool = false, token: String = "", pcName: String = "") {
        self.seq = seq; self.pair = pair; self.token = token; self.pcName = pcName
    }

    enum CodingKeys: String, CodingKey { case seq, pair, token, pcName = "pc_name" }

    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        seq = try c.decode(UInt64.self, forKey: .seq)
        pair = (try? c.decode(Bool.self, forKey: .pair)) ?? false
        token = (try? c.decode(String.self, forKey: .token)) ?? ""
        pcName = (try? c.decode(String.self, forKey: .pcName)) ?? ""
    }
}

/// Frame 17: what the phone does about a `PairBluetoothRequest`.
public struct PairBluetoothState: Codable, Equatable, Sendable {
    public enum Step: String, Codable, Sendable {
        /// Bluetooth is off: iOS's own alert asks the user to turn it on
        case bluetoothOffPrompted = "bluetooth_off_prompted"
        /// connecting the Bluetooth link with the bond this phone has
        case connecting
        /// running setup's one pairing with the PC's setup service
        case pairing
        case failed
    }

    public var seq: UInt64
    public var state: Step
    /// why it failed, in plain words for the PC's window
    public var reason: String?

    public init(seq: UInt64, state: Step, reason: String? = nil) { self.seq = seq; self.state = state; self.reason = reason }
}

public struct Bye: Codable, Equatable, Sendable {
    public var reason: String
    public init(reason: String) { self.reason = reason }
}

public struct OpenRequest: Codable, Equatable, Sendable {
    public var service: String
    public var priority: Priority
    public var stream: Bool

    public init(service: String, priority: Priority, stream: Bool) {
        self.service = service; self.priority = priority; self.stream = stream
    }

    enum CodingKeys: String, CodingKey { case service, priority, stream }

    // a priority this side does not know is treated as interactive rather than refusing the open
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        service = try c.decode(String.self, forKey: .service)
        priority = (try? c.decode(Priority.self, forKey: .priority)) ?? .interactive
        stream = (try? c.decode(Bool.self, forKey: .stream)) ?? false
    }
}

/// The speed test report: what the sender of the frame received. "up" is PC to phone.
public struct SpeedReport: Codable, Equatable, Sendable {
    public var dir: String
    public var bytes: UInt64
    public var ms: UInt64

    public init(dir: String, bytes: UInt64, ms: UInt64) { self.dir = dir; self.bytes = bytes; self.ms = ms }

    /// megabits per second; 0 when nothing was timed
    public var mbps: Double { ms == 0 ? 0 : Double(bytes) * 8 / Double(ms) / 1000 }
}

public enum OpenErrorCode: String, Codable, Sendable {
    case unknown, bandwidth, busy, refused
}

public struct OpenError: Codable, Equatable, Sendable {
    public var code: OpenErrorCode
    public var msg: String
    public init(code: OpenErrorCode, msg: String) { self.code = code; self.msg = msg }
}

// MARK: - big endian helpers

extension Array where Element == UInt8 {
    mutating func appendBE<T: FixedWidthInteger>(_ v: T) {
        var x = v.bigEndian
        Swift.withUnsafeBytes(of: &x) { append(contentsOf: $0) }
    }

    func readBE<T: FixedWidthInteger>(at i: Int) -> T {
        var v: T = 0
        for k in 0..<MemoryLayout<T>.size { v = v << 8 | T(self[i + k]) }
        return v
    }
}
