// Throughput, loss and latency of one method that worked, measured phone -> PC over a fresh
// connection of that method (MeasureFrame in LinkProbeCore has the frame formats):
//   1. RTT: echo frames every 20 ms for about 30 % of the window, on the idle link
//   2. load: reliable methods send numbered 1200-byte frames as fast as the transport takes them
//      (32 in flight); unreliable ones send paced numbered datagrams (UDP and QUIC DATAGRAM
//      2000/s of 1100 bytes, about 17.6 Mbit/s; WebRTC data channels 200/s through the web view)
//   3. summary: the PC answers with the counts it received (received, reordered, duplicated,
//      bytes, longest gap between arrivals)
// Request/response methods (http, https, icmp) only repeat their probe: RTT and failed probes.

import Foundation
import Network
import LinkProbeCore

protocol MeasureChannel: AnyObject {
    var reliable: Bool { get }
    /// frames per second for paced sending; 0 = as fast as `send` completes (backpressure)
    var paceHz: Double { get }
    var frameBytes: Int { get }
    func open(_ ready: @escaping (String?) -> Void)
    func send(_ text: String, _ accepted: @escaping () -> Void)
    func close()
}

final class StreamChannel: MeasureChannel {
    let reliable = true, paceHz = 0.0, frameBytes = 1200
    private let engine: EngineBase, endpoint: Network.NWEndpoint, mk: () -> NWParameters, method: String
    private var c: NWConnection?
    init(engine: EngineBase, method: String, endpoint: Network.NWEndpoint, params: @escaping () -> NWParameters) {
        self.engine = engine; self.method = method; self.endpoint = endpoint; mk = params
    }
    func open(_ ready: @escaping (String?) -> Void) {
        let c = NWConnection(to: endpoint, using: engine.params(mk()))
        self.c = c
        var done = false
        func finish(_ e: String?) { if !done { done = true; ready(e) } }
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.engine.readLines(c, via: "measure \(self.method) [\(self.engine.ifTag(c))]")
                finish(nil)
            case .failed(let e), .waiting(let e): finish("\(e)")
            default: break
            }
        }
        c.start(queue: engine.q)
        engine.q.asyncAfter(deadline: .now() + 8) { finish("connect timeout") }
    }
    func send(_ text: String, _ accepted: @escaping () -> Void) {
        c?.send(content: Data((text + "\n").utf8), completion: .contentProcessed { _ in accepted() })
    }
    func close() { c?.cancel(); c = nil }
}

final class WSChannel: MeasureChannel {
    let reliable = true, paceHz = 0.0, frameBytes = 1200
    private let engine: EngineBase, url: String, tls: Bool, method: String
    private var c: NWConnection?
    init(engine: EngineBase, method: String, url: String, tls: Bool) { self.engine = engine; self.method = method; self.url = url; self.tls = tls }
    func open(_ ready: @escaping (String?) -> Void) {
        guard let u = URL(string: url) else { ready("bad url"); return }
        let c = NWConnection(to: .url(u), using: engine.params(engine.wsParams(tls: tls)))
        self.c = c
        var done = false
        func finish(_ e: String?) { if !done { done = true; ready(e) } }
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.engine.msgReceive(c, via: "measure \(self.method) [\(self.engine.ifTag(c))]") { self.engine.wsSend(c, $0) }
                finish(nil)
            case .failed(let e), .waiting(let e): finish("\(e)")
            default: break
            }
        }
        c.start(queue: engine.q)
        engine.q.asyncAfter(deadline: .now() + 8) { finish("connect timeout") }
    }
    func send(_ text: String, _ accepted: @escaping () -> Void) {
        guard let c = c else { return }
        engine.wsSend(c, text, completion: accepted)
    }
    func close() { c?.cancel(); c = nil }
}

final class UDPChannel: MeasureChannel {
    let reliable = false, paceHz = 2000.0, frameBytes = 1100
    private let sock: UDPSock, host: String, port: UInt16
    init(sock: UDPSock, host: String, port: UInt16) { self.sock = sock; self.host = host; self.port = port }
    func open(_ ready: @escaping (String?) -> Void) { ready(nil) }   // replies arrive through the engine's socket handler
    func send(_ text: String, _ accepted: @escaping () -> Void) { _ = sock.send(Data(text.utf8), host: host, port: port); accepted() }
    func close() {}
}

final class QuicDatagramChannel: MeasureChannel {
    let reliable = false, paceHz = 2000.0, frameBytes = 1000
    private let engine: EngineBase, host: String, port: UInt16, method: String
    private var c: NWConnection?
    init(engine: EngineBase, method: String, host: String, port: UInt16) { self.engine = engine; self.method = method; self.host = host; self.port = port }
    func open(_ ready: @escaping (String?) -> Void) {
        let c = NWConnection(to: engine.ep(host, port), using: engine.params(NWParameters(quic: engine.quicDatagramOptions())))
        self.c = c
        var done = false
        func finish(_ e: String?) { if !done { done = true; ready(e) } }
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                self.engine.msgReceive(c, via: "measure \(self.method) [\(self.engine.ifTag(c))]") { r in c.send(content: Data(r.utf8), completion: .contentProcessed { _ in }) }
                finish(nil)
            case .failed(let e), .waiting(let e): finish("\(e)")
            default: break
            }
        }
        c.start(queue: engine.q)
        engine.q.asyncAfter(deadline: .now() + 8) { finish("connect timeout") }
    }
    func send(_ text: String, _ accepted: @escaping () -> Void) {
        c?.send(content: Data(text.utf8), completion: .contentProcessed { _ in }); accepted()
    }
    func close() { c?.cancel(); c = nil }
}

final class RTCChannel: MeasureChannel {
    let reliable: Bool, paceHz = 200.0, frameBytes = 1100
    private let bridge: RTCBridge, label: String
    init(bridge: RTCBridge, label: String) { self.bridge = bridge; self.label = label; reliable = label == "rel" }
    func open(_ ready: @escaping (String?) -> Void) { ready(nil) }
    func send(_ text: String, _ accepted: @escaping () -> Void) { bridge.send(label, text); accepted() }
    func close() {}
}

/// One measurement run on the engine's queue.
final class Measurer {
    private let engine: EngineBase, method: String, secs: Double, target: Target?, round: Bool
    private var m: LinkMetrics
    private var done: ((LinkMetrics) -> Void)?
    private var ch: MeasureChannel?
    private var rtts: [Double] = []
    private var report: MeasureFrame?
    private var loadStart = 0.0, loadEnd = 0.0
    private var seq = 0, inFlight = 0, lastAccept = 0.0
    private var loading = false
    // measurement v2 (one matched-load round)
    private var echoBucket: [Int: Int] = [:]
    private var buckets: [[Double]] = [[], [], [], []]
    private var sweepReports: [Int: SweepStats] = [:]
    private var firstEcho: Double?
    private var echoSeq = 0
    private var rb = RoundBuilder()
    private var roundStart = 0.0

    init(engine: EngineBase, method: String, secs: Int, target: Target?, round: Bool = false, done: @escaping (LinkMetrics) -> Void) {
        self.engine = engine; self.method = method; self.secs = Double(secs); self.target = target; self.round = round; self.done = done
        m = LinkMetrics(method: method, set: engine.set, ok: false, detail: "", reliable: false, secs: Double(secs))
    }

    func start() {
        engine.q.async { self.begin() }
    }

    private func begin() {
        guard let t = target else {
            let inbound = engine.inb[method] != nil
            finish(ok: false, inbound ? "only the PC -> phone direction worked; the phone cannot open this method" : "this method did not work in the run")
            return
        }
        switch t {
        case .stream(let e, let mk): ch = StreamChannel(engine: engine, method: method, endpoint: e, params: mk)
        case .ws(let url, let tls): ch = WSChannel(engine: engine, method: method, url: url, tls: tls)
        case .udp(let s, let h, let p): ch = UDPChannel(sock: s, host: h, port: p)
        case .quicdg(let h, let p): ch = QuicDatagramChannel(engine: engine, method: method, host: h, port: p)
        case .rtc(let b, let l): ch = RTCChannel(bridge: b, label: l)
        case .repeatProbe(let run): repeatProbe(run); return
        }
        m.reliable = ch!.reliable
        engine.inTrackers[method] = SeqTracker()
        engine.measureSinks[method] = { [weak self] f in self?.frame(f) }
        ch!.open { [weak self] err in
            guard let self = self else { return }
            self.engine.q.async {
                if let e = err { self.finish(ok: false, "could not open \(self.method): \(e)"); return }
                if self.round { self.runRound() } else { self.rttPhase() }
            }
        }
    }

    private func frame(_ f: MeasureFrame) {
        switch f {
        case .echoReply(_, let seq, let t):
            if round {
                if let b = echoBucket.removeValue(forKey: seq) {
                    let ms = nowMs() - t
                    if firstEcho == nil { firstEcho = ms }
                    if buckets.count <= b { buckets += [[Double]](repeating: [], count: b + 1 - buckets.count) }
                    buckets[b].append(ms)
                }
            } else if !loading { rtts.append(nowMs() - t) }
        case .report: if report == nil { report = f }
        case .sweepReport(_, let step, let stats): sweepReports[step] = stats
        default: break
        }
    }

    private func rttPhase() {
        let end = nowMs() + min(1500, secs * 300)
        var n = 0
        func tick() {
            guard engine.alive else { finish(ok: false, "stopped"); return }
            if nowMs() >= end { engine.q.asyncAfter(deadline: .now() + 0.2) { self.loadPhase() }; return }
            n += 1
            ch?.send(MeasureFrame.echo(method: method, seq: n, sendMs: nowMs()).text) {}
            engine.q.asyncAfter(deadline: .now() + 0.02) { tick() }
        }
        tick()
    }

    private func loadPhase() {
        guard let ch = ch else { return }
        loading = true
        loadStart = nowMs(); lastAccept = loadStart
        let loadMs = max(1000, secs * 1000 - min(1500, secs * 300) - 700)
        let end = loadStart + loadMs
        if ch.paceHz == 0 {
            func pump() {
                while inFlight < 32 && nowMs() < end {
                    inFlight += 1
                    sendData { [weak self] in
                        guard let self = self else { return }
                        self.engine.q.async {
                            self.inFlight -= 1
                            let t = nowMs()
                            if t < end { self.m.stallMaxMs = max(self.m.stallMaxMs ?? 0, t - self.lastAccept) }
                            self.lastAccept = t
                            if t < end { pump() } else if self.inFlight == 0 { self.summaryPhase() }
                        }
                    }
                }
            }
            pump()
            engine.q.asyncAfter(deadline: .now() + loadMs / 1000 + 3) { if self.loading { self.summaryPhase() } }
        } else {
            let tickMs = 5.0, perTick = max(1, Int((ch.paceHz * tickMs / 1000).rounded()))
            func tick() {
                guard engine.alive else { finish(ok: false, "stopped"); return }
                if nowMs() >= end { summaryPhase(); return }
                for _ in 0..<perTick { sendData {} }
                engine.q.asyncAfter(deadline: .now() + tickMs / 1000) { tick() }
            }
            tick()
        }
    }

    private func sendData(_ accepted: @escaping () -> Void) {
        guard let ch = ch else { return }
        let f = MeasureFrame.data(method: method, seq: seq, sendMs: nowMs(), pad: ch.frameBytes)
        seq += 1
        m.sent += 1; m.sentBytes += ch.frameBytes
        ch.send(f.text, accepted)
    }

    private func summaryPhase() {
        guard loading else { return }
        loading = false
        loadEnd = nowMs()
        var tries = 0
        func ask() {
            if report != nil || tries >= 6 { complete(); return }
            tries += 1
            ch?.send(MeasureFrame.summary(method: method, sent: m.sent, bytes: m.sentBytes).text) {}
            engine.q.asyncAfter(deadline: .now() + 0.35) { ask() }
        }
        engine.q.asyncAfter(deadline: .now() + 0.2) { ask() }
    }

    private func complete() {
        finishMetrics(&m, rtts: rtts, loadMs: loadEnd - loadStart, report: report)
        if report == nil { m.detail = "the PC sent no P2PR report; counts are the phone's own" }
        m.ok = !rtts.isEmpty || report != nil
        if !m.ok { m.detail = "no echo and no report came back" }
        finish(ok: m.ok, m.detail)
    }


    // MARK: measurement v2

    /// Echoes every `echoEvery` seconds into `bucket`, and load at `rateBps` (infinity: as fast as the
    /// channel takes it, 32 in flight) in `frame`-byte frames, for `dur` or until `maxFrames`.
    private func phase(bucket: Int, dur: Double, rateBps: Double, frame: Int, echoEvery: Double, maxFrames: Int?, then: @escaping (Int, Double) -> Void) {
        guard let ch = ch else { then(0, 0); return }
        let start = nowMs(), end = start + dur * 1000
        var nextEcho = start
        var bytes = 0, sentFrames = 0, inflight = 0
        func sendFrame() {
            let f = MeasureFrame.data(method: method, seq: seq, sendMs: nowMs(), pad: frame)
            seq += 1; sentFrames += 1; bytes += frame
            m.sent += 1; m.sentBytes += frame
            ch.send(f.text) {}
        }
        func tick() {
            guard engine.alive else { then(sentFrames, (nowMs() - start) / 1000); return }
            let now = nowMs()
            if now >= end || (maxFrames.map { sentFrames >= $0 } ?? false) { then(sentFrames, (now - start) / 1000); return }
            if echoEvery > 0 && now >= nextEcho {
                echoSeq += 1
                echoBucket[echoSeq] = bucket
                ch.send(MeasureFrame.echo(method: method, seq: echoSeq, sendMs: nowMs()).text) {}
                nextEcho += echoEvery * 1000
            }
            if rateBps > 0 && (maxFrames.map { sentFrames < $0 } ?? true) {
                if rateBps.isInfinite {
                    if ch.paceHz == 0 {
                        while inflight < 32 {
                            inflight += 1
                            let f = MeasureFrame.data(method: method, seq: seq, sendMs: nowMs(), pad: frame)
                            seq += 1; sentFrames += 1; bytes += frame
                            ch.send(f.text) { [weak self] in self?.engine.q.async { inflight -= 1 } }
                        }
                    } else {
                        for _ in 0..<max(1, Int((ch.paceHz * 0.005).rounded())) { sendFrame() }
                    }
                } else {
                    let due = Int(rateBps / 8 * (now - start) / 1000)
                    var burst = 0
                    while bytes + frame <= due && burst < 256 && (maxFrames.map { sentFrames < $0 } ?? true) { sendFrame(); burst += 1 }
                }
            }
            engine.q.asyncAfter(deadline: .now() + 0.002) { tick() }
        }
        tick()
    }

    private func sendMarker(_ f: MeasureFrame, copies: Int, then: @escaping () -> Void) {
        func go(_ n: Int) {
            ch?.send(f.text) {}
            if n + 1 < copies { engine.q.asyncAfter(deadline: .now() + 0.002) { go(n + 1) } } else { then() }
        }
        go(0)
    }

    private func query(step: Int, tries: Int, then: @escaping (SweepStats?) -> Void) {
        var n = 0
        func ask() {
            if let r = sweepReports[step] { then(r); return }
            if n >= tries { then(nil); return }
            n += 1
            ch?.send(MeasureFrame.sweepQuery(method: method, step: step).text) {}
            engine.q.asyncAfter(deadline: .now() + (tries > 1 ? 0.25 : 3.0)) { ask() }
        }
        ask()
    }

    private func settle(_ s: Double, _ next: @escaping () -> Void) { engine.q.asyncAfter(deadline: .now() + s) { next() } }

    private func runRound() {
        guard let ch = ch else { finish(ok: false, "no channel"); return }
        roundStart = nowMs()
        let reliable = ch.reliable
        let cfgScale = secs <= 2 ? 0.5 : (secs <= 5 ? 1.0 : 2.0)
        let idleDur = 0.6 * cfgScale, audioDur = 0.6 * cfgScale, satDur = 0.8 * cfgScale, videoDur = 0.8 * cfgScale, stepDur = 0.3 * max(cfgScale, 0.67)
        var stepId = 0
        func finishRound() {
            rb.idle = buckets[0]; rb.audio = buckets[1]; rb.sat = buckets[3]
            if reliable { rb.video = buckets[2] }
            rb.firstEchoMs = firstEcho
            rb.secs = (nowMs() - roundStart) / 1000
            var mm = m
            mm.round = rb.json
            mm.rttSamples = rb.idle.count
            mm.rttP50Ms = percentile(rb.idle, 50); mm.rttP99Ms = percentile(rb.idle, 99); mm.jitterMs = jitter(rb.idle)
            mm.throughputMbps = rb.goodputMbps ?? rb.steps.map { $0.rateMbps * (1 - $0.loss) }.max()
            m = mm
            m.ok = !rb.idle.isEmpty
            finish(ok: m.ok, m.ok ? "round" : "no echo came back")
        }
        func video() {
            guard reliable else { finishRound(); return }
            let target = min(50.0, (rb.goodputMbps ?? 50.0) * 0.85) * 1e6
            stepId += 1
            let id = stepId
            sendMarker(.sweepStart(method: method, step: id, kbps: 0, seq0: seq, count: 1 << 48), copies: 1) {
                self.phase(bucket: 2, dur: videoDur, rateBps: target, frame: ch.frameBytes, echoEvery: 0.02, maxFrames: nil) { _, _ in
                    self.query(step: id, tries: 1) { _ in self.settle(0.1) { finishRound() } }
                }
            }
        }
        func saturate() {
            if reliable {
                stepId += 1
                let id = stepId
                sendMarker(.sweepStart(method: method, step: id, kbps: 0, seq0: seq, count: 1 << 48), copies: 1) {
                    self.phase(bucket: 3, dur: satDur, rateBps: .infinity, frame: ch.frameBytes, echoEvery: 0.02, maxFrames: nil) { _, _ in
                        self.query(step: id, tries: 1) { g in
                            if let g = g {
                                if g.spanMs > 50 { self.rb.goodputMbps = Double(g.bytes) * 8 / (g.spanMs / 1000) / 1e6 }
                                self.rb.gapMs = g.gapMs
                            }
                            self.settle(0.1) { video() }
                        }
                    }
                }
            } else {
                var ids: [Int] = []
                func nextStep() {
                    let maxRate = 160.0
                    guard let rate = SweepPlanner.nextRate(done: rb.steps, maxRate: maxRate) else { return endSweep() }
                    stepId += 1
                    let id = stepId
                    let count = max(8, Int((rate * 1e6 / 8 * stepDur / Double(ch.frameBytes)).rounded(.up)))
                    let bucket = 3 + id
                    ids.append(bucket)
                    sendMarker(.sweepStart(method: method, step: id, kbps: Int(rate * 1000), seq0: seq, count: count), copies: 3) {
                        self.phase(bucket: bucket, dur: stepDur * 3, rateBps: rate * 1e6, frame: ch.frameBytes, echoEvery: 0.02, maxFrames: count) { sent, secs in
                            let achieved = Double(sent * ch.frameBytes) * 8 / max(secs, 1e-3) / 1e6
                            self.query(step: id, tries: 4) { g in
                                guard let g = g else { return endSweep() }
                                let rec = SweepStepRecord(rateMbps: rate, sent: sent, received: min(g.received, sent), owdP50: g.owdP50, owdP90: g.owdP90, gapMs: g.gapMs,
                                                          reorderDepth: g.reorder, lossRuns: g.runs, senderOK: achieved >= 0.9 * rate)
                                self.rb.steps.append(rec)
                                if !rec.senderOK { self.rb.capped = true }
                                nextStep()
                            }
                        }
                    }
                }
                func endSweep() {
                    // the saturated point is the last step's echoes; the camera point is the step nearest the camera bitrate
                    if let last = ids.last, last < buckets.count { buckets[3] = buckets[last] }
                    if let i = rb.steps.lastIndex(where: { $0.rateMbps <= 50 * 1.001 }) ?? rb.steps.indices.first, i < ids.count, ids[i] < buckets.count { rb.video = buckets[ids[i]] }
                    settle(0.1) { finishRound() }
                }
                nextStep()
            }
        }
        sendMarker(.sweepStart(method: method, step: 0, kbps: 0, seq0: 0, count: 0), copies: reliable ? 1 : 3) {
            self.phase(bucket: 0, dur: idleDur, rateBps: 0, frame: 0, echoEvery: 0.01, maxFrames: nil) { _, _ in
                self.settle(0.15) {
                    self.phase(bucket: 1, dur: audioDur, rateBps: 0.128e6, frame: 320, echoEvery: 0.02, maxFrames: nil) { _, _ in
                        self.settle(0.15) { saturate() }
                    }
                }
            }
        }
    }

    private func repeatProbe(_ run: @escaping Runner) {
        m.reliable = true
        let end = nowMs() + secs * 1000
        var fails = 0
        func next() {
            guard engine.alive, nowMs() < end else {
                m.rttSamples = rtts.count
                m.rttP50Ms = percentile(rtts, 50); m.rttP99Ms = percentile(rtts, 99); m.jitterMs = jitter(rtts)
                m.sent = rtts.count + fails; m.received = rtts.count
                m.lossPct = m.sent > 0 ? Double(fails) / Double(m.sent) * 100 : nil
                finish(ok: !rtts.isEmpty, "request/response method: RTT of repeated probes only, no throughput")
                return
            }
            let t0 = nowMs()
            run { v, _ in
                self.engine.q.async {
                    if v != nil { self.rtts.append(nowMs() - t0) } else { fails += 1 }
                    next()
                }
            }
        }
        next()
    }

    private func finish(ok: Bool, _ detail: String) {
        guard let cb = done else { return }
        done = nil
        engine.measureSinks[method] = nil
        if let t = engine.inTrackers[method], t.received > 0 {
            m.inReceived = t.received; m.inReordered = t.reordered; m.inDuplicated = t.duplicated
            m.inBytes = t.bytes; m.inStallMaxMs = t.maxGapMs
        }
        m.ok = ok; m.detail = detail
        ch?.close(); ch = nil
        cb(m)
    }
}
