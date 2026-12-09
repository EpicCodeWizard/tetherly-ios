import CMicRT
import SwiftUI

/// Developer mode only. Fed by the 10 Hz snapshot; the audio path never formats a string.
struct HUDView: View {
    let model: AppModel

    var body: some View {
        let s = model.engineState
        let t = model.telemetry
        VStack(alignment: .leading, spacing: 2) {
            Text("\(s.inputName)\(s.dataSourceName.isEmpty ? "" : " · \(s.dataSourceName)")\(s.polarPattern.isEmpty ? "" : " · \(s.polarPattern)") · \(s.unitName)")
            Text(String(format: "%@ %d ch %.0f Hz · IO %.2f ms (%d frames) · in latency %.2f ms",
                        AudioEngine.formatName(s.sampleFormat), s.channels, s.sampleRate, s.ioBuffer * 1000, s.ioFrames, s.inputLatency * 1000))
            Text("mode \(s.mode) · gain \(String(format: "%.2f", s.gain))\(s.gainSettable ? "" : " fixed") · buffers \(t.minFrames)..\(t.maxFrames) frames")
            ForEach(s.warnings, id: \.self) { warning($0) }
            ForEach(s.grants.filter(\.differs)) { g in warning("\(g.name): asked \(g.requested), got \(g.granted)") }
            if let e = model.lastError { Text(e).foregroundStyle(.red) }
            if let e = model.transportError { Text(e).foregroundStyle(.red) }
            HStack(spacing: 12) {
                connection("audio (link realtime)", t.audioConnected)
                connection("sideband (link interactive)", t.sidebandConnected)
            }
            Text(String(format: "%.0f buffers/s · %.0f kbit/s · sent %llu · dropped %llu · spills %llu · unsent %llu",
                        t.buffersPerSecond, t.kbps, t.packetsSent, t.dropped, t.spills, t.unsent))
            if let b = model.benchStatus { Label(b, systemImage: "timer").foregroundStyle(.cyan) }
            if model.isRecording { Label("recording", systemImage: "record.circle").foregroundStyle(.red) }
            if SettingsEngine.shared.bool("app.hudStageTable") != false { stageTable }
            Text("render err \(t.renderErrors) · discont \(t.discontinuities) · send err \(t.sendErrors) · ring ovf \(t.ringOverflows) · handoff ovf \(t.handoffOverflows)")
            Text("connects \(t.audioConnects)/\(t.sidebandConnects) · refused \(t.refused) · pings \(t.pings) · interruptions \(t.interruptions) · routes \(t.routeChanges)")
            Text("thermal \(model.thermal)")
            if !t.tenSecond.isEmpty { Text("10 s: " + t.tenSecond) }
        }
        .font(.system(size: 10, design: .monospaced))
        .padding(6)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
        .onAppear { model.setStagesLive(true) }
        .onDisappear { model.setStagesLive(false) }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
    }

    private func connection(_ name: String, _ connected: Bool) -> some View {
        HStack(spacing: 4) {
            Circle().fill(connected ? Color.green : Color.gray).frame(width: 6, height: 6)
            Text("\(name) \(connected ? "connected" : "listening")")
        }
        .foregroundStyle(connected ? .green : .gray)
    }

    @ViewBuilder private var stageTable: some View {
        if model.telemetry.warmingUp {
            Text("warming up (first \(TelemetryAggregator.warmupBuffers) buffers discarded)")
        } else {
            Text("stage µs              mean    p50    p95    p99  p99.9    max")
            ForEach(model.telemetry.stages) { s in
                let st = s.stats
                Text(s.name.padding(toLength: 21, withPad: " ", startingAt: 0)
                     + String(format: "%6.0f %6.0f %6.0f %6.0f %6.0f %6.0f", st.mean, st.p50, st.p95, st.p99, st.p999, st.max)
                     + (st.regressed ? " up" : ""))
                    .foregroundStyle(st.regressed ? .red : .white)
            }
        }
    }
}
