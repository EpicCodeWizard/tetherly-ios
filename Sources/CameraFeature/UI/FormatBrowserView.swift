import AVFoundation
import CamerafySettings
import SwiftUI
import L10n

struct FormatBrowserView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("camera.ui.devMode") private var devMode = false

    var body: some View {
        NavigationStack {
            List {
                QuickPickSection(model: model) { dismiss() }
                if devMode {
                    Section(L("camera.formats.allFormats")) {
                        ForEach(model.devices) { d in
                            NavigationLink(L("camera.formats.deviceRow", ["name": d.name, "type": d.typeName, "count": "\(d.formats.count)"])) {
                                DeviceFormatsView(model: model, device: d) { dismiss() }
                            }
                        }
                    }
                    Section(L("camera.formats.absentTypes")) {
                        Text(model.absentDeviceTypes.joined(separator: ", "))
                    }
                }
            }
            .navigationTitle(L("camera.formats.title"))
            .toolbar { Button(L("common.done")) { dismiss() } }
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
            Picker(L("camera.formats.camera"), selection: $deviceID) {
                ForEach(model.devices) { Text($0.name).tag($0.id) }
            }
            Picker(L("camera.formats.resolution"), selection: $resolution) {
                ForEach(resolutions, id: \.self) { Text($0).tag($0) }
            }
            if devMode {
                Picker(L("camera.formats.pixelFormat"), selection: $subtype) {
                    ForEach(subtypes, id: \.self) { Text($0.fourCC).tag($0) }
                }
            }
            Picker(L("camera.formats.frameRate"), selection: $rate) {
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
                    Text(switching ? L("camera.formats.switching") : isCurrent ? L("camera.formats.inUse") : L("camera.formats.useThisFormat"))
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
        return RiskWarning(title: L("camera.formats.risk.title"),
                           message: L("camera.formats.risk.message", ["reason": reason]))
    }
}

private struct RateLabel: View {
    let rate: FrameRate
    let risky: Bool

    var body: some View {
        if risky {
            Label(L("camera.formats.rateFps", ["rate": rate.label]), systemImage: "exclamationmark.triangle.fill")
        } else {
            Text(L("camera.formats.rateFps", ["rate": rate.label]))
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
            Label(L("camera.formats.markedFailed", ["reason": failed]), systemImage: "xmark.octagon.fill")
                .font(.footnote).foregroundStyle(.red)
            Button(L("camera.formats.clearFailedMark")) {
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
            Button(L("camera.formats.useAnyway"), role: .destructive) { onContinue() }
            Button(L("common.cancel"), role: .cancel) {}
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
            Section(L("camera.formats.device.section")) {
                row(L("camera.formats.device.type"), L("camera.formats.device.typeValue", ["type": device.typeName, "position": "\(device.position)"]))
                row(L("camera.formats.device.lowLightBoost"), device.isLowLightBoostSupported)
                row(L("camera.formats.device.smoothAF"), device.isSmoothAutoFocusSupported)
                row(L("camera.formats.device.torch"), device.hasTorch)
                row(L("camera.formats.device.focusModes"), device.focusModes.isEmpty ? L("camera.formats.device.fixedFocus") : device.focusModes.joined(separator: ", "))
                row(L("camera.formats.device.exposureModes"), device.exposureModes.joined(separator: ", "))
                if !device.constituents.isEmpty {
                    row(L("camera.formats.device.constituents"), device.constituents.joined(separator: ", "))
                    row(L("camera.formats.device.switchOverZoom"), device.switchOverZoomFactors.map { fmt($0) }.joined(separator: ", "))
                }
            }
            Section(L("camera.formats.device.formats")) {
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
            Section(L("camera.formats.detail.section", ["index": "\(format.index)"])) {
                row(L("camera.formats.detail.resolution"), format.resolution)
                row(L("camera.formats.detail.mediaSubtype"), format.subtype.fourCC)
                row(L("camera.formats.detail.frameRateRanges"), format.frameRateRanges.map { L("camera.formats.detail.range", ["from": fmt($0.lowerBound), "to": fmt($0.upperBound)]) }.joined(separator: ", "))
                row(L("camera.formats.detail.binned"), format.isBinned)
                row(L("camera.formats.detail.videoHDR"), format.isHDRSupported)
                row(L("camera.formats.detail.colorSpaces"), format.colorSpaces.joined(separator: ", "))
                row(L("camera.formats.detail.multiCam"), format.isMultiCamSupported)
                row(L("camera.formats.detail.iso"), L("camera.formats.detail.range", ["from": fmt(Double(format.minISO)), "to": fmt(Double(format.maxISO))]))
                row(L("camera.formats.detail.exposure"), L("camera.formats.detail.range", ["from": shutter(format.minExposure), "to": shutter(format.maxExposure)]))
                row(L("camera.formats.detail.fieldOfView"), "\(fmt(Double(format.fieldOfView)))°")
                row(L("camera.formats.detail.maxZoom"), fmt(format.maxZoom))
                row(L("camera.formats.detail.stabilization"), format.stabilizationModes.isEmpty ? L("camera.formats.detail.none") : format.stabilizationModes.joined(separator: ", "))
                row(L("camera.formats.detail.globalToneMapping"), format.isGlobalToneMappingSupported)
                row(L("camera.formats.detail.centerStage"), format.isCenterStageSupported)
                row(L("camera.formats.detail.autoFrameRate"), format.isAutoFrameRateSupported.map { $0 ? L("camera.formats.yes") : L("camera.formats.no") } ?? L("camera.formats.detail.autoFrameRateUnavailable"))
            }
            Section(L("camera.formats.useThisFormat")) {
                Picker(L("camera.formats.frameRate"), selection: $rate) {
                    ForEach(format.frameRates, id: \.self) { r in RateLabel(rate: r, risky: format.risk(r) != nil).tag(r) }
                }
                FormatRiskNote(format: format, rate: rate, tick: $healthTick)
                Picker(L("camera.formats.detail.outputPixelFormat"), selection: $pixelFormat) {
                    ForEach(model.outputPixelFormats, id: \.self) { pf in
                        Text(pf == format.subtype ? L("camera.formats.detail.native", ["format": pf.fourCC]) : L("camera.formats.detail.converted", ["format": pf.fourCC])).tag(pf)
                    }
                }
                if pixelFormat != format.subtype {
                    Text(L("camera.formats.detail.conversionNote"))
                        .foregroundStyle(.orange)
                }
                Button(L("camera.formats.useThisFormat")) {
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
    LabeledContent(label, value: value ? L("camera.formats.yes") : L("camera.formats.no"))
}

private func unique<T: Hashable>(_ items: [T]) -> [T] {
    var seen = Set<T>()
    return items.filter { seen.insert($0).inserted }
}
