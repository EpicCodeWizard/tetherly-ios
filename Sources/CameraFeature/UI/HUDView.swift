import CameraRuntime
import SwiftUI
import L10n

/// Developer mode only. Fed by the 10 Hz snapshot; the frame path never formats a string.
struct HUDView: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let a = model.applied, let d = model.device(a.selection.deviceID) {
                let f = d.formats[a.selection.formatIndex]
                Text(L("camera.hud.format", ["device": d.name, "resolution": f.resolution, "subtype": f.subtype.fourCC, "pixelFormat": a.pixelFormat.fourCC, "stabilization": "\(a.stabilization)"]))
                Text(L("camera.hud.fps", ["requested": a.selection.frameRate.label, "min": String(format: "%.3f", a.achievedMinFPS),
                                          "max": String(format: "%.3f", a.achievedMaxFPS), "measured": String(format: "%.3f", model.telemetry.measuredFPS)]))
                ForEach(a.warnings, id: \.self) { warning($0) }
            }
            if let e = model.lastError { Text(e).foregroundStyle(.red) }
            if let e = model.transportError { Text(e).foregroundStyle(.red) }
            streamLines
            if let b = model.benchStatus { Label(b, systemImage: "timer").foregroundStyle(.cyan) }
            stageTable
            let t = model.telemetry
            Text(L("camera.hud.frames", ["frames": "\(t.framesTotal)", "late": "\(t.dropLate)", "buffers": "\(t.dropOutOfBuffers)", "discontinuity": "\(t.dropDiscontinuity)", "other": "\(t.dropOther)", "ringOverflow": "\(t.ringOverflow)"]))
            Text(L("camera.hud.thermal", ["thermal": model.thermal, "pressure": model.pressure]))
            if !model.telemetry.tenSecond.isEmpty { Text(L("camera.hud.tenSecond", ["stats": model.telemetry.tenSecond])) }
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
            connection(L("camera.hud.videoChannel"), t.videoConnected)
            connection(L("camera.hud.sidebandChannel"), t.sidebandConnected)
        }
        if let s = model.encoderSetup {
            Text(L("camera.hud.encoder", ["profile": "\(s.config.profile.rawValue)", "width": "\(s.width)", "height": "\(s.height)", "rate": s.rate.label,
                                       "bitrate": String(format: "%.1f", t.bitrateMbps), "slices": String(format: "%.1f", t.avgSlices),
                                       "idr": "\(t.idrFrames)", "drops": "\(t.sidebandDropped)"]))
            Text(L("camera.hud.encoderErrors", ["dropped": "\(t.encoderDropped)", "errors": "\(t.encoderErrors + t.submitErrors)", "sendFailures": "\(t.sendFailures)", "awaitSkips": "\(t.awaitSkips)", "extraCallbacks": "\(t.extraCallbacks)", "idrRequests": "\(t.idrRequests.reduce(0, +))"]))
            Text(L("camera.hud.encoderInfo", ["id": s.encoderID ?? L("camera.hud.unknown"), "hardware": s.hardware.map { $0 ? L("camera.hud.yes") : L("camera.hud.no") } ?? L("camera.hud.unknown"), "source": "\(s.hardwareSource)"]))
            ForEach(s.failedProperties, id: \.self) { warning(L("camera.hud.vtRejected", ["property": $0])) }
            if let w = s.hardwareWarning { warning(w) }
        } else {
            Text(L("camera.hud.notStreaming")).foregroundStyle(.red)
        }
    }

    private func connection(_ name: String, _ connected: Bool) -> some View {
        HStack(spacing: 4) {
            Circle().fill(connected ? Color.green : Color.gray).frame(width: 6, height: 6)
            Text(connected ? L("camera.hud.connected", ["name": name]) : L("camera.hud.listening", ["name": name]))
        }
        .foregroundStyle(connected ? .green : .gray)
    }

    @ViewBuilder private var stageTable: some View {
        if model.telemetry.warmingUp {
            Text(L("camera.hud.warmingUp", ["count": "\(TelemetryAggregator.warmupFrames)"]))
        } else {
            Text(L("camera.hud.stageHeader"))
            ForEach(model.telemetry.stages) { s in
                let st = s.stats
                Text(s.name.padding(toLength: 21, withPad: " ", startingAt: 0)
                     + String(format: "%6.0f %6.0f %6.0f %6.0f %6.0f %6.0f", st.mean, st.p50, st.p95, st.p99, st.p999, st.max)
                     + (st.regressed ? L("camera.hud.regressed") : ""))
                    .foregroundStyle(st.regressed ? .red : .white)
            }
        }
    }
}
