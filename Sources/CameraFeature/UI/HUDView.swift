import CamerafyRT
import SwiftUI

/// Developer mode only. Fed by the 10 Hz snapshot; the frame path never formats a string.
struct HUDView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let a = model.applied, let d = model.device(a.selection.deviceID) {
                let f = d.formats[a.selection.formatIndex]
                Text("\(d.name) · \(f.resolution) \(f.subtype.fourCC) to \(a.pixelFormat.fourCC) · stab \(a.stabilization)")
                Text(String(format: "fps req %@ · device %.3f to %.3f · measured %.3f",
                            a.selection.frameRate.label, a.achievedMinFPS, a.achievedMaxFPS, model.telemetry.measuredFPS))
                ForEach(a.warnings, id: \.self) { warning($0) }
            }
            if let e = model.lastError { Text(e).foregroundStyle(.red) }
            if let e = model.transportError { Text(e).foregroundStyle(.red) }
            streamLines
            if let b = model.benchStatus { Label(b, systemImage: "timer").foregroundStyle(.cyan) }
            stageTable
            let t = model.telemetry
            Text("frames \(t.framesTotal) · drops late \(t.dropLate) buf \(t.dropOutOfBuffers) disc \(t.dropDiscontinuity) other \(t.dropOther) · ring ovf \(t.ringOverflow)")
            Text("thermal \(model.thermal) · pressure \(model.pressure)")
            if !model.telemetry.tenSecond.isEmpty { Text("10 s: " + model.telemetry.tenSecond) }
            Text(model.backgroundStatus)
                .foregroundStyle(model.backgroundStatus.contains("NOT") || model.backgroundStatus.contains("interrupted") ? .yellow : .white)
        }
        .font(.system(size: 10, design: .monospaced))
        .padding(6)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 6))
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
    }

    @ViewBuilder private var streamLines: some View {
        let t = model.telemetry
        HStack(spacing: 12) {
            connection("video channel", t.videoConnected)
            connection("sideband channel", t.sidebandConnected)
        }
        if let s = model.encoderSetup {
            Text("H.264 \(s.config.profile.rawValue) \(s.width)×\(s.height)@\(s.rate.label)   "
                 + String(format: "%.1f Mbps   %.1f slices   IDR %llu   drops %llu", t.bitrateMbps, t.avgSlices, t.idrFrames, t.sidebandDropped))
            Text("enc drop \(t.encoderDropped) err \(t.encoderErrors + t.submitErrors) · send fail \(t.sendFailures) · await-IDR skip \(t.awaitSkips) · progressive cb \(t.extraCallbacks) · IDR req \(t.idrRequests.reduce(0, +))")
            Text("encoder \(s.encoderID ?? "unknown") · hardware \(s.hardware.map { $0 ? "yes" : "no" } ?? "unknown") (\(s.hardwareSource))")
            ForEach(s.failedProperties, id: \.self) { warning("VT rejected \($0)") }
            if let w = s.hardwareWarning { warning(w) }
        } else {
            Text("Not streaming. Encoder failed to start.").foregroundStyle(.red)
        }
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
            Text("warming up (first \(TelemetryAggregator.warmupFrames) frames discarded)")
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
