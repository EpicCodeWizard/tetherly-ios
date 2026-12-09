import SwiftUI

struct ContentView: View {
    @State private var model = CameraModule.shared.model
    @State private var showFormats = false
    @State private var showSettings = false
    @AppStorage("camera.ui.devMode") private var devMode = false
    @Environment(\.openURL) private var openURL

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch model.phase {
            case .starting:
                LoaderView(status: model.loadingStatus)
            case .unauthorized:
                VStack(spacing: 16) {
                    Text("Camerafy needs the camera to stream to your computer.")
                        .multilineTextAlignment(.center)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    }
                    .buttonStyle(.bordered)
                    .tint(LoaderView.accent)
                }
                .padding(32)
            case .noCamera:
                Text(model.lastError?.split(separator: "\n").first.map(String.init) ?? "No camera found.")
                    .multilineTextAlignment(.center)
                    .padding(32)
            case .running:
                // always in the hierarchy: PiP only auto-starts if this layer is on screen with frames flowing
                SampleBufferPreview(view: model.background.previewView).ignoresSafeArea()
                StreamOverlay(model: model)
                controls
            }
        }
        .foregroundStyle(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .tint(LoaderView.accent)
        .sheet(isPresented: $showFormats) { FormatBrowserView(model: model).tint(LoaderView.accent) }
        .sheet(isPresented: $showSettings) { SettingsView(model: model).tint(LoaderView.accent) }
        .onChange(of: model.applied?.selection.deviceID) { _, id in
            if let id { model.background.track(deviceID: id) }
        }
    }

    private var controls: some View {
        VStack(spacing: 10) {
            if devMode {
                ScrollView { HUDView(model: model).frame(maxWidth: .infinity, alignment: .leading) }
                    .scrollIndicators(.hidden)
                    .frame(maxHeight: .infinity, alignment: .top)
            } else {
                if !model.telemetry.videoConnected, !model.cameraPaused {
                    Text("Waiting for your computer")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.black.opacity(0.55), in: Capsule())
                }
                Spacer(minLength: 0)
            }
            if let message = model.userMessage {
                Text(message)
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
                    .onTapGesture { model.dismissNotice() }
            }
            HStack(spacing: 12) {
                Button { showFormats = true } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "camera.aperture")
                        Text(formatLabel).monospacedDigit()
                        if model.isApplying { MiniSpinner(size: 14) }
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 48)
                    .foregroundStyle(LoaderView.accent)
                    .background(.black.opacity(0.55), in: Capsule())
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(model.isApplying)
                .accessibilityLabel("Format \(formatLabel)")
                Spacer(minLength: 0)
                if devMode { BenchMenu(model: model) }
                Button { showSettings = true } label: { CircleIcon(systemName: "gearshape") }
                    .buttonStyle(PressableButtonStyle())
                    .accessibilityLabel("Settings")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var formatLabel: String {
        guard let a = model.applied, let d = model.device(a.selection.deviceID), d.formats.indices.contains(a.selection.formatIndex) else {
            return "Formats"
        }
        return "\(d.formats[a.selection.formatIndex].height)p\(a.selection.frameRate.label)"
    }
}

private struct StreamOverlay: View {
    let model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pulse = false

    var body: some View {
        let paused = model.cameraPaused
        if paused || model.telemetry.videoConnected {
            ZStack {
                Color(white: 0.12).opacity(0.75).ignoresSafeArea()
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        if !paused {
                            Circle()
                                .fill(LoaderView.accent)
                                .frame(width: 9, height: 9)
                                .opacity(pulse ? 0.35 : 1)
                        }
                        Text(paused ? "Camera paused" : "Streaming")
                            .font(.title3.weight(.semibold))
                    }
                    if !paused, let detail { Text(detail).font(.footnote).foregroundStyle(.white.opacity(0.6)) }
                }
            }
            .allowsHitTesting(false)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) { pulse = true }
            }
        }
    }

    private var detail: String? {
        guard let s = model.encoderSetup else { return nil }
        return "\(s.height)p · \(s.rate.label) fps"
    }
}

private struct CircleIcon: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 18, weight: .semibold))
            .frame(width: 48, height: 48)
            .foregroundStyle(LoaderView.accent)
            .background(.black.opacity(0.55), in: Circle())
    }
}

private struct BenchMenu: View {
    let model: AppModel

    var body: some View {
        Menu {
            Button("Encoder bench") { model.runEncoderBench() }
            Button("Network bench") { model.runTransportBench() }
            Button("Switch bench") { model.runSwitchBench() }
            Button("FPS ladder") { model.runFPSLadder() }
            Button("Latency bench") { model.runLatencyBench() }
        } label: {
            if model.benchStatus != nil {
                MiniSpinner(size: 18)
                    .frame(width: 48, height: 48)
                    .background(.black.opacity(0.55), in: Circle())
            } else {
                CircleIcon(systemName: "wrench.and.screwdriver")
            }
        }
        .accessibilityLabel("Benchmarks")
        .disabled(model.benchStatus != nil)
    }
}
