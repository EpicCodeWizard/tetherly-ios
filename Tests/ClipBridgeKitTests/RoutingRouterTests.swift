import Foundation
import Testing
@testable import ClipBridgeKit

@Suite struct RoutingRouterTests {
    let clock = FakeClock()

    func router(wired: FakeLink, wireless: FakeLink, cached: BridgeMode?) -> (BridgeRouter, MemoryModeCache) {
        let cache = MemoryModeCache(cached)
        return (BridgeRouter(wired: wired, wireless: wireless, cache: cache, clock: clock), cache)
    }

    @Test func cachedWiredWorksAndWirelessIsNotTried() async throws {
        let ch = FakeChannel()
        let wired = FakeLink(.wired, clock: clock, .connect(ch, afterMs: 30))
        let wireless = FakeLink(.wireless, clock: clock, .unreachable)
        let (r, cache) = router(wired: wired, wireless: wireless, cached: .wired)
        let out = try await r.send([text("hi")])
        #expect(out.mode == .wired)
        #expect(out.items == 1)
        #expect(out.bytes == 2)
        #expect(out.ms == 30)
        #expect(wireless.timeouts.isEmpty)
        #expect(wired.timeouts == [.milliseconds(500)])
        #expect(wired.intents == [.send])
        #expect(cache.load() == .wired)
        #expect(ch.sent == [text("hi")])
        #expect(ch.closed == 1)
    }

    @Test func noCacheDefaultsToWiredFirst() async throws {
        let wired = FakeLink(.wired, clock: clock, .connect(FakeChannel(), afterMs: 1))
        let wireless = FakeLink(.wireless, clock: clock, .connect(FakeChannel(), afterMs: 1))
        let (r, cache) = router(wired: wired, wireless: wireless, cached: nil)
        #expect(await r.preferredMode == .wired)
        _ = try await r.send([text("a")])
        #expect(wireless.timeouts.isEmpty)
        #expect(cache.load() == .wired)
    }

    @Test func cachedWiredWrongRecoversOnWirelessAndUpdatesCache() async throws {
        let ch = FakeChannel()
        let wired = FakeLink(.wired, clock: clock, .unreachable)
        let wireless = FakeLink(.wireless, clock: clock, .connect(ch, afterMs: 40))
        let (r, cache) = router(wired: wired, wireless: wireless, cached: .wired)
        let out = try await r.send([text("x")])
        #expect(out.mode == .wireless)
        #expect(out.ms == 540)
        #expect(cache.load() == .wireless)
        #expect(wired.timeouts == [.milliseconds(500)])
        #expect(wireless.timeouts == [.milliseconds(500)])
        // Next run starts with wireless.
        wired.set(.connect(FakeChannel(), afterMs: 1))
        _ = try await r.send([text("y")])
        #expect(wireless.timeouts.count == 2)
        #expect(wired.timeouts.count == 1)
    }

    @Test func cachedWirelessWrongRecoversOnWired() async throws {
        let wired = FakeLink(.wired, clock: clock, .connect(FakeChannel(), afterMs: 25))
        let wireless = FakeLink(.wireless, clock: clock, .unreachable)
        let (r, cache) = router(wired: wired, wireless: wireless, cached: .wireless)
        let out = try await r.receive(decide: { _ in true })
        #expect(out.mode == .wired)
        #expect(cache.load() == .wired)
        #expect(wired.intents == [.receive])
    }

    @Test func neitherReachableFailsWithCachedModeWithinBudget() async throws {
        let wired = FakeLink(.wired, clock: clock, .unreachable)
        let wireless = FakeLink(.wireless, clock: clock, .unreachable)
        let (r, cache) = router(wired: wired, wireless: wireless, cached: .wireless)
        let start = clock.nowMs()
        await #expect(throws: RouterError.unreachable(.wireless)) { try await r.send([text("x")]) }
        #expect(clock.nowMs() - start <= 1200)
        #expect(RouterError.unreachable(.wireless).message == "PC not reachable (wireless)")
        #expect(cache.load() == .wireless)
    }

    @Test func secondProbeIsShortenedToStayInBudget() async throws {
        // First probe overruns its window (slow listener setup); the second gets what is left.
        let wired = FakeLink(.wired, clock: clock, .connect(FakeChannel(), afterMs: 0))
        final class Burner: BridgeLink, @unchecked Sendable {
            let mode = BridgeMode.wireless
            let clock: FakeClock
            init(_ c: FakeClock) { clock = c }
            func probe(intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)? { clock.advance(900); return nil }
        }
        let r2 = BridgeRouter(wired: wired, wireless: Burner(clock), cache: MemoryModeCache(.wireless), clock: clock)
        _ = try await r2.send([text("x")])
        #expect(wired.timeouts == [.milliseconds(200)])
    }

    @Test func budgetExhaustedSkipsSecondProbe() async throws {
        final class Burner: BridgeLink, @unchecked Sendable {
            let mode = BridgeMode.wired
            let clock: FakeClock
            init(_ c: FakeClock) { clock = c }
            func probe(intent: Intent, timeout: Duration) async throws -> (any BridgeChannel)? { clock.advance(1090); return nil }
        }
        let wireless = FakeLink(.wireless, clock: clock, .connect(FakeChannel(), afterMs: 0))
        let r = BridgeRouter(wired: Burner(clock), wireless: wireless, cache: MemoryModeCache(.wired), clock: clock)
        await #expect(throws: RouterError.unreachable(.wired)) { try await r.send([text("x")]) }
        #expect(wireless.timeouts.isEmpty)
    }

    @Test func hangingProbeIsCutOffByTheBackstop() async throws {
        let wired = FakeLink(.wired, clock: clock, .hang)
        let wireless = FakeLink(.wireless, clock: clock, .hang)
        let r = BridgeRouter(wired: wired, wireless: wireless, cache: MemoryModeCache(.wired))
        let t0 = ContinuousClock.now
        await #expect(throws: RouterError.unreachable(.wired)) { try await r.send([text("x")]) }
        let took = ContinuousClock.now - t0
        #expect(took < .milliseconds(1600))
        #expect(took >= .milliseconds(900))
    }

    @Test func definiteProbeErrorIsReportedWhenNothingWorks() async throws {
        let wired = FakeLink(.wired, clock: clock, .unreachable)
        let wireless = FakeLink(.wireless, clock: clock, .fail(.notPaired))
        let (r, _) = router(wired: wired, wireless: wireless, cached: .wired)
        await #expect(throws: RouterError.notPaired) { try await r.send([text("x")]) }
    }

    @Test func definiteProbeErrorDoesNotBlockTheOtherTransport() async throws {
        let wired = FakeLink(.wired, clock: clock, .connect(FakeChannel(), afterMs: 1))
        let wireless = FakeLink(.wireless, clock: clock, .fail(.notPaired))
        let (r, cache) = router(wired: wired, wireless: wireless, cached: .wireless)
        let out = try await r.send([text("x")])
        #expect(out.mode == .wired)
        #expect(cache.load() == .wired)
    }

    @Test func transferTimeoutAfterProbeDoesNotFallBack() async throws {
        let ch = FakeChannel(.fail(.timedOut))
        let wired = FakeLink(.wired, clock: clock, .connect(ch, afterMs: 1))
        let wireless = FakeLink(.wireless, clock: clock, .connect(FakeChannel(), afterMs: 1))
        let (r, _) = router(wired: wired, wireless: wireless, cached: .wired)
        await #expect(throws: RouterError.timedOut) { try await r.send([text("x")]) }
        #expect(wireless.timeouts.isEmpty)
        #expect(ch.closed == 1)
    }

    @Test func unknownTransferErrorMapsToPcError() async throws {
        let ch = FakeChannel(.otherError)
        let wired = FakeLink(.wired, clock: clock, .connect(ch, afterMs: 1))
        let (r, _) = router(wired: wired, wireless: FakeLink(.wireless, clock: clock, .unreachable), cached: .wired)
        await #expect(throws: RouterError.failed) { _ = try await r.receive(decide: { _ in true }) }
        #expect(ch.closed == 1)
    }

    @Test func concurrentOperationsAreBusy() async throws {
        let ch = FakeChannel(.hang)
        let wired = FakeLink(.wired, clock: clock, .connect(ch, afterMs: 1))
        let (r, _) = router(wired: wired, wireless: FakeLink(.wireless, clock: clock, .unreachable), cached: .wired)
        let first = Task { try await r.send([text("a")]) }
        try await Task.sleep(for: .milliseconds(100))
        await #expect(throws: RouterError.busy) { try await r.send([text("b")]) }
        let st = await r.status()
        #expect(st.reachable == false)
        #expect(st.message == "Another transfer is running")
        first.cancel()
        _ = try? await first.value
    }

    @Test func receiveReportsSummaryAndDecline() async throws {
        let rich = ClipItem([
            ClipRepresentation(uti: UTI.html, data: Data("<b>a</b>".utf8)),
            ClipRepresentation(uti: UTI.plainText, data: Data("a".utf8)),
        ])
        let wired = FakeLink(.wired, clock: clock, .connect(FakeChannel(bundle: [rich]), afterMs: 1))
        let (r, _) = router(wired: wired, wireless: FakeLink(.wireless, clock: clock, .unreachable), cached: .wired)
        let got = try await r.receive(decide: { $0.needsForeground })
        #expect(got.summary.needsForeground)
        #expect(!got.summary.hasWindowsEntries)
        #expect(got.items == [rich])
        wired.set(.connect(FakeChannel(bundle: [rich]), afterMs: 1))
        let declined = try await r.receive(decide: { _ in false })
        #expect(declined.declined)
        #expect(declined.items.isEmpty)
    }

    @Test func statusUsesProbeAndFillsMode() async throws {
        let reply = BridgeStatusResult(reachable: true, mode: nil, pcName: "DESKTOP-1", protocol: 2, capabilities: ["send"])
        let wireless = FakeLink(.wireless, clock: clock, .connect(FakeChannel(status: reply), afterMs: 3))
        let (r, cache) = router(wired: FakeLink(.wired, clock: clock, .unreachable), wireless: wireless, cached: .wired)
        let st = await r.status()
        #expect(st.reachable)
        #expect(st.mode == .wireless)
        #expect(st.pcName == "DESKTOP-1")
        #expect(wireless.intents == [.status])
        #expect(cache.load() == .wireless)
    }

    @Test func statusUnreachable() async {
        let (r, _) = router(wired: FakeLink(.wired, clock: clock, .unreachable),
                            wireless: FakeLink(.wireless, clock: clock, .unreachable), cached: .wired)
        let st = await r.status()
        #expect(!st.reachable)
        #expect(st.message == "PC not reachable (wired)")
    }

    @Test func summaryFlagsFollowManifestRules() {
        let oneImage = ClipItem([ClipRepresentation(uti: UTI.png, data: Data([1]))])
        #expect(!BundleSummary(items: [oneImage, text("a")]).needsForeground)
        let win = ClipItem([
            ClipRepresentation(uti: UTI.plainText, data: Data("a".utf8)),
            ClipRepresentation(uti: UTI.windowsPrefix + "s.13", data: Data([0]), desc: Data(repeating: 0, count: 20)),
        ])
        let s = BundleSummary(items: [win])
        #expect(!s.needsForeground)
        #expect(s.hasWindowsEntries)
        #expect(s.repCount == 2)
        #expect(s.totalBytes == 2)
    }
}
