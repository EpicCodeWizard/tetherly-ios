import AVFoundation
import CamerafySettings
import SwiftUI

struct FormatBrowserView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("camera.ui.devMode") private var devMode = false

    var body: some View {
        NavigationStack {
            List {
                QuickPickSection(model: model) { dismiss() }
                if devMode {
                    Section("All formats") {
                        ForEach(model.devices) { d in
                            NavigationLink("\(d.name) · \(d.typeName) · \(d.formats.count) formats") {
                                DeviceFormatsView(model: model, device: d) { dismiss() }
                            }
                        }
                    }
                    Section("Camera types not on this device") {
                        Text(model.absentDeviceTypes.joined(separator: ", "))
                    }
                }
            }
            .navigationTitle("Formats")
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct QuickPickSection: View {
    let model: AppModel
    let done: () -> Void
    @State private var deviceID = ""
    @State private var resolution = ""
    @State private var subtype: OSType = 0
    @State private var rate = FrameRate(value: 1, timescale: 30)
    @State private var risk: RiskWarning?
    @AppStorage("camera.ui.devMode") private var devMode = false
    @State private var switching = false
    @State private var healthTick = 0

    private var device: DeviceInfo? { model.device(deviceID) }
    private var resolutions: [String] { unique(device?.formats.map(\.resolution) ?? []) }
    private var subtypes: [OSType] { unique(device?.formats.filter { $0.resolution == resolution }.map(\.subtype) ?? []) }
    private var candidates: [FormatInfo] {
        device?.formats.filter { $0.resolution == resolution && $0.subtype == subtype } ?? []
    }
    private var rates: [FrameRate] { unique(candidates.flatMap(\.frameRates)).sorted { $0.fps < $1.fps } }
    private var safeRates: [FrameRate] { rates.filter { $0.fps <= FrameRateLimits.safeFPS + 0.01 } }
    // When several share resolution and subtype, prefer one that streams, then follow dev.preferBinned.
    private var match: FormatInfo? {
        let binned = SettingsEngine.shared.bool("dev.preferBinned") ?? false
        func rank(_ f: FormatInfo) -> Int { (f.streamRefusal(rate) == nil ? 0 : 2) + (f.isBinned == binned ? 0 : 1) }
        return candidates.filter { $0.supports(rate) }.sorted { rank($0) < rank($1) }.first
    }
    private var isCurrent: Bool {
        guard let a = model.applied, let match else { return false }
        return a.selection.deviceID == deviceID && a.selection.formatIndex == match.index && a.selection.frameRate == rate
    }

    var body: some View {
        Section {
            Picker("Camera", selection: $deviceID) {
                ForEach(model.devices) { Text($0.name).tag($0.id) }
            }
            Picker("Resolution", selection: $resolution) {
                ForEach(resolutions, id: \.self) { Text($0).tag($0) }
            }
            if devMode {
                Picker("Pixel format", selection: $subtype) {
                    ForEach(subtypes, id: \.self) { Text($0.fourCC).tag($0) }
                }
            }
            Picker("Frame rate", selection: $rate) {
                ForEach(rates, id: \.self) { r in RateLabel(rate: r, risky: rateIsRisky(r)).tag(r) }
            }
            if let match {
                FormatRiskNote(format: match, rate: rate, tick: $healthTick)
            }
            Button {
                guard let match else { return }
                if let r = match.risk(rate) { risk = r } else { use(match, allowRefused: false) }
            } label: {
                HStack {
                    Text(switching ? "Switching" : isCurrent ? "In use" : "Use this format")
                    Spacer()
                    if switching { MiniSpinner() }
                }
            }
            .disabled(match == nil || isCurrent || switching || model.isApplying || match?.failedMark(rate) != nil)
        }
        .riskAlert($risk) { if let match { use(match, allowRefused: true) } }
        .onAppear(perform: loadCurrent)
        .onChange(of: model.isApplying) { _, applying in
            if switching, !applying {
                switching = false
                done()
            }
        }
        .onChange(of: deviceID) { if !resolutions.contains(resolution) { resolution = resolutions.first ?? "" } }
        .onChange(of: resolution) { if !subtypes.contains(subtype) { subtype = subtypes.first ?? 0 } }
        .onChange(of: subtype) { if !rates.contains(rate) { rate = safeRates.last ?? rates.first ?? rate } }
    }

    private func rateIsRisky(_ r: FrameRate) -> Bool {
        candidates.filter { $0.supports(r) }.allSatisfy { $0.risk(r) != nil }
    }

    private func use(_ match: FormatInfo, allowRefused: Bool) {
        var sel = CaptureSelection(deviceID: deviceID, formatIndex: match.index, frameRate: rate, pixelFormat: match.subtype)
        sel.allowRefused = allowRefused && match.streamRisk(rate) != nil
        switching = true
        model.apply(sel)
    }

    private func loadCurrent() {
        guard let a = model.applied, let d = model.device(a.selection.deviceID) else { return }
        let f = d.formats[a.selection.formatIndex]
        deviceID = d.id
        resolution = f.resolution
        subtype = f.subtype
        rate = a.selection.frameRate
    }
}

extension FormatInfo {
    func streamRisk(_ rate: FrameRate) -> String? { StreamLimits.risk(width: width, height: height, fps: rate.fps) }

    func failedMark(_ rate: FrameRate) -> String? { StreamLimits.failedMark(width: width, height: height, fps: rate.fps) }

    /// The popup for a risky format, or nil when it streams without asking.
    func risk(_ rate: FrameRate) -> RiskWarning? {
        if let w = Risks.frameRate(rate.fps) { return w }
        guard let reason = streamRisk(rate) else { return nil }
        return RiskWarning(title: "Use this format?",
                           message: "\(reason) It can freeze the hardware encoder, and the phone may need a restart.")
    }
}

private struct RateLabel: View {
    let rate: FrameRate
    let risky: Bool

    var body: some View {
        if risky {
            Label("\(rate.label) fps", systemImage: "exclamationmark.triangle.fill")
        } else {
            Text("\(rate.label) fps")
        }
    }
}

/// The warning under the pickers, and the failed mark with a way to clear it.
private struct FormatRiskNote: View {
    let format: FormatInfo
    let rate: FrameRate
    @Binding var tick: Int

    var body: some View {
        let _ = tick
        if let failed = format.failedMark(rate) {
            Label("Marked failed on this phone. \(failed) Clear the mark to try it once more.", systemImage: "xmark.octagon.fill")
                .font(.footnote).foregroundStyle(.red)
            Button("Clear failed mark") {
                FormatHealth.clearFailure(FormatHealth.key(format.width, format.height, rate.fps))
                tick += 1
            }
        } else if let w = format.risk(rate) {
            Label(w.message, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(.orange)
        }
    }
}

extension View {
    func riskAlert(_ risk: Binding<RiskWarning?>, onContinue: @escaping () -> Void) -> some View {
        alert(risk.wrappedValue?.title ?? "", isPresented: Binding(get: { risk.wrappedValue != nil }, set: { if !$0 { risk.wrappedValue = nil } }),
              presenting: risk.wrappedValue) { _ in
            Button("Use anyway", role: .destructive) { onContinue() }
            Button("Cancel", role: .cancel) {}
        } message: { w in
            Text(w.message)
        }
    }
}

private struct DeviceFormatsView: View {
    let model: AppModel
    let device: DeviceInfo
    let done: () -> Void

    var body: some View {
        List {
            Section("Device") {
                row("Type", "\(device.typeName), \(device.position)")
                row("Low light boost supported", device.isLowLightBoostSupported)
                row("Smooth AF supported", device.isSmoothAutoFocusSupported)
                row("Torch", device.hasTorch)
                row("Focus modes", device.focusModes.isEmpty ? "none (fixed focus)" : device.focusModes.joined(separator: ", "))
                row("Exposure modes", device.exposureModes.joined(separator: ", "))
                if !device.constituents.isEmpty {
                    row("Constituents", device.constituents.joined(separator: ", "))
                    row("Switch-over zoom", device.switchOverZoomFactors.map { fmt($0) }.joined(separator: ", "))
                }
            }
            Section("Formats") {
                ForEach(device.formats) { f in
                    NavigationLink(f.summary) { FormatDetailView(model: model, device: device, format: f, done: done) }
                        .font(.system(.footnote, design: .monospaced))
                }
            }
        }
        .navigationTitle(device.name)
    }
}

private struct FormatDetailView: View {
    let model: AppModel
    let device: DeviceInfo
    let format: FormatInfo
    let done: () -> Void
    @State private var rate = FrameRate(value: 1, timescale: 30)
    @State private var pixelFormat: OSType = 0
    @State private var risk: RiskWarning?
    @State private var healthTick = 0

    private func use() {
        var sel = CaptureSelection(deviceID: device.id, formatIndex: format.index, frameRate: rate, pixelFormat: pixelFormat)
        sel.allowRefused = format.streamRisk(rate) != nil
        model.apply(sel)
        done()
    }

    var body: some View {
        List {
            Section("Format #\(format.index)") {
                row("Resolution", format.resolution)
                row("Media subtype", format.subtype.fourCC)
                row("Frame rate ranges", format.frameRateRanges.map { "\(fmt($0.lowerBound)) to \(fmt($0.upperBound))" }.joined(separator: ", "))
                row("Binned", format.isBinned)
                row("Video HDR", format.isHDRSupported)
                row("Color spaces", format.colorSpaces.joined(separator: ", "))
                row("Multi-cam", format.isMultiCamSupported)
                row("ISO", "\(fmt(Double(format.minISO))) to \(fmt(Double(format.maxISO)))")
                row("Exposure", "\(shutter(format.minExposure)) to \(shutter(format.maxExposure))")
                row("Field of view", "\(fmt(Double(format.fieldOfView)))°")
                row("Max zoom", fmt(format.maxZoom))
                row("Stabilization", format.stabilizationModes.isEmpty ? "none" : format.stabilizationModes.joined(separator: ", "))
                row("Global tone mapping", format.isGlobalToneMappingSupported)
                row("Center Stage", format.isCenterStageSupported)
                row("Auto frame rate", format.isAutoFrameRateSupported.map { $0 ? "yes" : "no" } ?? "n/a (iOS 18+)")
            }
            Section("Use this format") {
                Picker("Frame rate", selection: $rate) {
                    ForEach(format.frameRates, id: \.self) { r in RateLabel(rate: r, risky: format.risk(r) != nil).tag(r) }
                }
                FormatRiskNote(format: format, rate: rate, tick: $healthTick)
                Picker("Output pixel format", selection: $pixelFormat) {
                    ForEach(model.outputPixelFormats, id: \.self) { pf in
                        Text(pf == format.subtype ? "\(pf.fourCC) (native)" : "\(pf.fourCC) (converted)").tag(pf)
                    }
                }
                if pixelFormat != format.subtype {
                    Text("iOS converts this from the camera's native format, which adds a little delay.")
                        .foregroundStyle(.orange)
                }
                Button("Use this format") {
                    if let r = format.risk(rate) { risk = r } else { use() }
                }
                .disabled(format.frameRates.isEmpty || format.failedMark(rate) != nil)
            }
        }
        .riskAlert($risk) { use() }
        .navigationTitle(format.summary)
        .onAppear {
            rate = format.safeFrameRates.last ?? format.frameRates.first ?? rate
            pixelFormat = format.subtype
        }
    }
}

private func row(_ label: String, _ value: String) -> some View {
    LabeledContent(label, value: value)
}

private func row(_ label: String, _ value: Bool) -> some View {
    LabeledContent(label, value: value ? "yes" : "no")
}

private func unique<T: Hashable>(_ items: [T]) -> [T] {
    var seen = Set<T>()
    return items.filter { seen.insert($0).inserted }
}
