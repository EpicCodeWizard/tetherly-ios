import Foundation

public enum SessionValidator {
    public enum Context: Sendable, Equatable {
        case wiredStream
        case reply
        case bundleBody
        case manifestBody
    }

    public static func context(for frames: [Frame]) -> Context {
        if frames.count == 1 {
            switch frames[0].type {
            case .ack, .error, .statusReply: return .reply
            case .bundleManifest: return .manifestBody
            default: break
            }
        }
        return .wiredStream
    }

    /// Throws SEQUENCE (or TOO_LARGE / BAD_FRAME from the bundle) on a violation, TRUNCATED if the sequence stops early.
    public static func validate(_ frames: [Frame], context: Context,
                                limits: FrameLimits = .standard) throws(ProtocolError) {
        let seq = { (m: String) in ProtocolError(.sequence, m) }
        switch context {
        case .reply:
            guard frames.count == 1 else { throw frames.isEmpty ? ProtocolError(nil, "no reply") : seq("extra frames") }
            guard [.ack, .error, .statusReply].contains(frames[0].type) else { throw seq("not a reply frame") }
        case .manifestBody:
            guard frames.count == 1 else { throw frames.isEmpty ? ProtocolError(nil, "no manifest") : seq("extra frames") }
            var a = BundleAssembler(limits: limits)
            guard frames[0].type == .bundleManifest else { throw seq("not a manifest") }
            try a.consume(frames[0])
        case .bundleBody:
            try validateBundle(frames[...], limits: limits)
        case .wiredStream:
            guard let first = frames.first else { throw ProtocolError(nil, "empty session") }
            if first.type == .error {
                guard frames.count == 1 else { throw seq("frame after ERROR") }
                return
            }
            guard first.type == .hello else { throw seq("frame before HELLO") }
            let hello = try Hello(decoding: first.payload)
            var rest = frames.dropFirst()
            if let i = rest.firstIndex(where: { $0.type == .error }) {
                guard i == rest.endIndex - 1 else { throw seq("frame after ERROR") }
                rest = rest[rest.startIndex..<i]
                if rest.contains(where: { $0.type == .hello }) { throw seq("second HELLO") }
                // ERROR may cut the session anywhere; what came before must be a valid prefix
                try validatePrefix(rest, hello: hello, limits: limits)
                return
            }
            if rest.contains(where: { $0.type == .hello }) { throw seq("second HELLO") }
            switch (hello.intent, hello.role) {
            case (.send, Hello.rolePhone), (.receive, Hello.rolePC):
                try validateBundle(rest, limits: limits)
            case (.receive, Hello.rolePhone):
                guard rest.count <= 1 else { throw seq("extra frames") }
                if let f = rest.first, f.type != .ack { throw seq("phone may only ACK") }
            case (.status, Hello.rolePhone):
                guard let f = rest.first else { throw ProtocolError(nil, "missing STATUS_REQUEST") }
                guard rest.count == 1, f.type == .statusRequest else { throw seq("expected STATUS_REQUEST") }
            default:
                throw seq("HELLO intent not valid for role")
            }
        }
    }

    private static func validateBundle(_ frames: ArraySlice<Frame>, limits: FrameLimits) throws(ProtocolError) {
        var a = BundleAssembler(limits: limits)
        for f in frames { try a.consume(f) }
        guard a.isComplete else { throw ProtocolError(nil, "bundle ended before END") }
    }

    private static func validatePrefix(_ frames: ArraySlice<Frame>, hello: Hello,
                                       limits: FrameLimits) throws(ProtocolError) {
        switch (hello.intent, hello.role) {
        case (.send, Hello.rolePhone), (.receive, Hello.rolePC):
            var a = BundleAssembler(limits: limits)
            for f in frames { try a.consume(f) }
            if a.isComplete { throw ProtocolError(.sequence, "frame after END") }
        case (.receive, Hello.rolePhone):
            guard frames.isEmpty else { throw ProtocolError(.sequence, "phone may only ACK") }
        case (.status, Hello.rolePhone):
            guard frames.allSatisfy({ $0.type == .statusRequest }), frames.count <= 1 else {
                throw ProtocolError(.sequence, "expected STATUS_REQUEST")
            }
        default:
            throw ProtocolError(.sequence, "HELLO intent not valid for role")
        }
    }
}
