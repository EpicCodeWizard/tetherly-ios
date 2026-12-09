import SwiftUI
import LinkProbe
import LinkProbeCore
import LinkXfer

/// DEVELOPER SCREEN, not onboarding: starts the link probe and shows what happens. Opening it
/// starts the listener (cable, and Bluetooth advertising unless the transport is Cable), so the PC
/// can run `tetherly.exe --tool linkprobe create-profile`. Leaving it stops everything.
struct LinkProbeDevView: View {
    @State private var transport: LinkTransport = LinkProbe.shared.transport
    @State private var results: [String: ProbeResult] = [:]
    @State private var metrics: [String: LinkMetrics] = [:]
    @State private var order: [String] = []

    private var probe: LinkProbe { LinkProbe.shared }

    var body: some View {
        List {
            Section {
                Picker("Transport", selection: $transport) {
                    Text("Bluetooth").tag(LinkTransport.auto)
                    Text("Cable").tag(LinkTransport.wiredOnly)
                }
                .pickerStyle(.segmented)
                Button(probe.isRunning ? "Restart" : "Start") { restart() }
            } footer: {
                Text("Bluetooth also keeps the cable listener open. Keep this screen open and the app in the foreground while the PC runs.")
            }
            Section("Status") {
                LabeledContent("Outcome", value: outcomeText)
                LabeledContent("Phase", value: String(describing: probe.progress.phase))
                Text(probe.progress.message).font(.footnote)
                if probe.progress.runSecs > 0, let started = probe.progress.runStartedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let left = max(0, probe.progress.runSecs - Int(ctx.date.timeIntervalSince(started)))
                        LabeledContent("Probing", value: "\(left) s left")
                    }
                }
                LabeledContent("Methods that worked", value: probe.progress.working.joined(separator: ", ").isEmpty ? "none yet" : probe.progress.working.joined(separator: ", "))
            }
            if !order.isEmpty {
                Section("Methods") {
                    ForEach(order, id: \.self) { key in
                        if let r = results[key] {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(r.set.rawValue) \(r.method) \(r.dir): \(r.status)").font(.footnote.bold())
                                Text(r.detail).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                }
            }
            if !metrics.isEmpty {
                Section("Measured") {
                    ForEach(metrics.keys.sorted(), id: \.self) { key in
                        if let m = metrics[key] {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(key): \(num(m.throughputMbps)) Mbit/s, rtt \(num(m.rttP50Ms)) / \(num(m.rttP99Ms)) ms, loss \(num(m.lossPct)) %")
                                    .font(.caption.monospaced())
                                if let r = roundSummary(m) { Text(r).font(.caption2.monospaced()).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            if let plan = storedPlan {
                Section {
                    ForEach(plan.picks, id: \.cls) { pick in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(pick.cls.title): \(pick.primary)").font(.footnote.bold())
                            Text("score \(num(pick.score)), \(num(pick.mbps)) Mbit/s, \(pick.recovery.mode), repair \(Int((pick.recovery.fecRatio * 100).rounded())) %, copies \(pick.recovery.copies), nack \(pick.recovery.nack ? "on" : "off")")
                                .font(.caption2.monospaced())
                            Text(pick.reason).font(.caption2).foregroundStyle(.secondary)
                            if !pick.alternates.isEmpty {
                                Text("also: " + pick.alternates.map { "\($0.key) \(num($0.score))" }.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if let m = plan.multipath {
                        Text("Bulk multipath: " + m.paths.map { "\($0.key) \(Int(($0.weight * 100).rounded())) %" }.joined(separator: " + ") + ", about \(num(m.expectedMbps)) Mbit/s")
                            .font(.caption2)
                    }
                } header: {
                    Text("Route plan per class")
                } footer: {
                    Text("From the PC's last probe, stored in the active profile. Probe time \(Int(plan.budgetS)) s.")
                }
            }
            Section("Profiles") {
                if probe.profiles.isEmpty { Text("None stored") }
                ForEach(probe.profiles, id: \.id) { p in
                    LabeledContent(p.name, value: p.link?.method ?? "no link")
                }
            }
            Section("Log") {
                ForEach(Array(probe.log.suffix(60).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption2.monospaced())
                }
            }
        }
        .navigationTitle("Link probe (developer)")
        .onAppear { restart() }
        .onDisappear { probe.cancel(); UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: transport) { _, t in probe.transport = t }
    }

    private var outcomeText: String {
        switch probe.outcome {
        case .idle: return "Idle"
        case .running: return "Waiting or running"
        case .chosen(let m, _): return "Chosen: \(m)"
        case .networkUnavailable(let w): return "No wireless link: \(w)"
        case .listed(let n): return n.isEmpty ? "No method connects" : "Connects: \(n.joined(separator: ", "))"
        case .reconnected(let p): return "Profile received: \(p)"
        case .failed(let w): return "Failed: \(w)"
        }
    }

    /// The plan the PC stored with the newest profile (`pcLink.plan`).
    private var storedPlan: LinkPlan? {
        guard let p = probe.profiles.max(by: { $0.updatedMs < $1.updatedMs }), let j = p.pcLink?["plan"],
              let d = try? JSONEncoder().encode(j) else { return nil }
        return LinkPlan.parse(d)
    }

    /// One line about a v2 round: idle and loaded RTT, goodput or sweep steps, whether our sender capped it.
    private func roundSummary(_ m: LinkMetrics) -> String? {
        guard let r = m.round else { return nil }
        func p50(_ k: String) -> Double? { percentile(r[k]?.array?.compactMap(\.double) ?? [], 50) }
        let steps = r["steps"]?.array?.count ?? 0
        let capped = r["capped"]?.bool == true
        return "idle \(num(p50("idle"))) ms, audio \(num(p50("audio"))) ms, loaded \(num(p50("sat"))) ms, " + (steps > 0 ? "\(steps) sweep steps" : "goodput \(num(r["goodput_mbps"]?.double)) Mbit/s") + (capped ? ", capped by this phone (lower bound)" : "")
    }

    private func num(_ v: Double?) -> String { v.map { String(format: "%.1f", $0) } ?? "-" }

    private func restart() {
        probe.cancel()
        probe.transport = transport
        results = [:]; metrics = [:]; order = []
        UIApplication.shared.isIdleTimerDisabled = true
        probe.start { p in
            if let r = p.lastResult {
                let key = "\(r.set.rawValue) \(r.method) \(r.dir)"
                if results[key] == nil { order.append(key) }
                results[key] = r
            }
            if let m = p.lastMetrics { metrics["\(m.set.rawValue) \(m.method)"] = m }
        }
    }
}
