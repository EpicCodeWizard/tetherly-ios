import Foundation
import Testing
@testable import ClipboardCore

struct RoutingFailingAcceptor: WiredAcceptor {
    func acceptOne(port: UInt16, timeout: Duration) async throws -> any ByteStream { throw BridgeError.noPC }
}

@Suite struct RoutingKitLinksTests {
    @Test func wiredAcceptFailureIsUnreachable() async throws {
        let link = WiredLink(acceptor: RoutingFailingAcceptor(), pairing: { nil })
        #expect(try await link.probe(intent: .send, timeout: .milliseconds(500)) == nil)
    }
}
