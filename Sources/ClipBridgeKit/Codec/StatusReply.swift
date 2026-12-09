import Foundation

/// Unknown keys are ignored; missing keys take defaults.
public struct StatusReply: Codable, Sendable, Equatable {
    /// The Windows toggle; nil when missing or not a known mode.
    public var mode: BridgeMode?
    public var pcName: String
    public var `protocol`: Int
    public var capabilities: [String]
    public var formats: Bool
    public var paired: Bool

    public init(mode: BridgeMode?, pcName: String, protocol: Int = Int(ClipBridgeProtocol.version),
                capabilities: [String] = [], formats: Bool = false, paired: Bool = false) {
        self.mode = mode; self.pcName = pcName; self.protocol = `protocol`
        self.capabilities = capabilities; self.formats = formats; self.paired = paired
    }

    private enum CodingKeys: String, CodingKey { case mode, pcName, `protocol`, capabilities, formats, paired }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = (try? c.decodeIfPresent(String.self, forKey: .mode)).flatMap(BridgeMode.init(rawValue:))
        pcName = (try? c.decodeIfPresent(String.self, forKey: .pcName)) ?? ""
        `protocol` = (try? c.decodeIfPresent(Int.self, forKey: .protocol)) ?? 0
        capabilities = (try? c.decodeIfPresent([String].self, forKey: .capabilities)) ?? []
        formats = (try? c.decodeIfPresent(Bool.self, forKey: .formats)) ?? false
        paired = (try? c.decodeIfPresent(Bool.self, forKey: .paired)) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(mode?.rawValue, forKey: .mode)
        try c.encode(pcName, forKey: .pcName)
        try c.encode(`protocol`, forKey: .protocol)
        try c.encode(capabilities, forKey: .capabilities)
        try c.encode(formats, forKey: .formats)
        try c.encode(paired, forKey: .paired)
    }

    /// Parses the JSON; anything that is not a JSON object is BAD_FRAME.
    public static func decode(_ data: Data) throws(ProtocolError) -> StatusReply {
        guard data.count <= Limits.maxStatusReply else { throw ProtocolError(.tooLarge, "status reply too large") }
        do {
            return try JSONDecoder().decode(StatusReply.self, from: data)
        } catch {
            throw ProtocolError(.badFrame, "bad status JSON")
        }
    }

    public func encoded() -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(self)) ?? Data("{}".utf8)
    }
}
