import MicrophoneRuntime
import SwiftUI
import L10n

/// Developer mode only. Fed by the 10 Hz snapshot; the audio path never formats a string.
struct HUDView: View {
    let model: AppModel

    var body: some View {
        let s = model.engineState
        let t = model.telemetry
        VStack(alignment: .leading, spacing: 2) {
            Text("\(s.inputName)\(s.dataSourceName.isEmpty ? "" : " · \(s.dataSourceName)")\(s.polarPattern.isEmpty ? "" : " · \(s.polarPattern)") · \(s.unitName)")
            Text(L("microphone.hud.format", ["format": AudioEngine.formatName(s.sampleFormat), "channels": "\(s.channels)", "rate": String(format: "%.0f", s.sampleRate),
                                         "io": String(format: "%.2f", s.ioBuffer * 1000), "frames": "\(s.ioFrames)", "latency": String(format: "%.2f", s.inputLatency * 1000)]))
            Text(s.gainSettable ? L("microphone.hud.mode", ["mode": "\(s.mode)", "gain": String(format: "%.2f", s.gain), "min": "\(t.minFrames)", "max": "\(t.maxFrames)"]) : L("microphone.hud.modeFixedGain", ["mode": "\(s.mode)", "gain": String(format: "%.2f", s.gain), "min": "\(t.minFrames)", "max": "\(t.maxFrames)"]))
            ForEach(s.warnings, id: \.self) { warning($0) }
            ForEach(s.grants.filter(\.differs)) { g in warning(L("microphone.hud.grant", ["name": g.name, "requested": g.requested, "granted": g.granted])) }
            if let e = model.lastError { Text(e).foregroundStyle(.red) }
            if let e = model.transportError { Text(e).foregroundStyle(.red) }
            HStack(spacing: 12) {
                connection(L("microphone.hud.audioChannel"), t.audioConnected)
                connection(L("microphone.hud.sidebandChannel"), t.sidebandConnected)
            }
            Text(L("microphone.hud.throughput", ["buffers": String(format: "%.0f", t.buffersPerSecond), "kbps": String(format: "%.0f", t.kbps),
                                             "sent": "\(t.packetsSent)", "dropped": "\(t.dropped)", "spills": "\(t.spills)", "unsent": "\(t.unsent)"]))
            if let b = model.benchStatus { Label(b, systemImage: "timer").foregroundStyle(.cyan) }
            if model.isRecording { Label(L("microphone.hud.recording"), systemImage: "record.circle").foregroundStyle(.red) }
            if SettingsEngine.shared.bool("app.hudStageTable") != false { stageTable }
            Text(L("microphone.hud.errors", ["render": "\(t.renderErrors)", "discontinuities": "\(t.discontinuities)", "send": "\(t.sendErrors)", "ringOverflows": "\(t.ringOverflows)", "handoffOverflows": "\(t.handoffOverflows)"]))
            Text(L("microphone.hud.connects", ["audio": "\(t.audioConnects)", "sideband": "\(t.sidebandConnects)", "refused": "\(t.refused)", "pings": "\(t.pings)", "interruptions": "\(t.interruptions)", "routes": "\(t.routeChanges)"]))
            Text(L("microphone.hud.thermal", ["thermal": model.thermal]))
            if !t.tenSecond.isEmpty { Text(L("microphone.hud.tenSecond", ["stats": t.tenSecond])) }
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
            Text(connected ? L("microphone.hud.connected", ["name": name]) : L("microphone.hud.listening", ["name": name]))
        }
        .foregroundStyle(connected ? .green : .gray)
    }

    @ViewBuilder private var stageTable: some View {
        if model.telemetry.warmingUp {
            Text(L("microphone.hud.warmingUp", ["count": "\(TelemetryAggregator.warmupBuffers)"]))
        } else {
            Text(L("microphone.hud.stageHeader"))
            ForEach(model.telemetry.stages) { s in
                let st = s.stats
                Text(s.name.padding(toLength: 21, withPad: " ", startingAt: 0)
                     + String(format: "%6.0f %6.0f %6.0f %6.0f %6.0f %6.0f", st.mean, st.p50, st.p95, st.p99, st.p999, st.max)
                     + (st.regressed ? L("microphone.hud.regressed") : ""))
                    .foregroundStyle(st.regressed ? .red : .white)
            }
        }
    }
}
