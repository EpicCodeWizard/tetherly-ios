import AVFoundation
import CameraFeature
import L10n
import SwiftUI
import UIKit

/// Setup's code scanner: a live camera view that reads the PC's setup QR and opens it as the
/// Camera app's link would (`Setup.open`). Capture runs only while this view is on screen, the
/// app is active and the webcam feature is not capturing. Metadata output only: no encoder.
struct QRScanner: View {
    /// A setup code was read (the session is already stopped).
    var onCode: (URL) -> Void = { _ in }

    @Environment(\.scenePhase) private var phase
    @State private var access = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var cameraBusy = CameraModule.shared.isCapturing
    @State private var note: String?
    @State private var noteClear: Task<Void, Never>?
    @State private var done = false

    private var live: Bool {
        access == .authorized && phase == .active && !cameraBusy && !done
    }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.black)
                if access == .authorized {
                    QRCaptureView(running: live, onString: found)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    // decorative only: codes are read anywhere in the camera frame
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(.white.opacity(0.5), lineWidth: 2)
                        .padding(14)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    if cameraBusy {
                        overlayText(L("scanner.cameraBusy"))
                    }
                } else if access == .denied || access == .restricted {
                    VStack(spacing: 12) {
                        Text(L("scanner.allowCamera"))
                            .font(.callout)
                            .foregroundStyle(.white)
                            .multilineTextAlignment(.center)
                        Button(L("common.openSettings")) {
                            if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(20)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .frame(maxWidth: 320)
            .accessibilityLabel(L("scanner.accessibilityLabel"))

            if let note {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
        }
        .animation(.smooth, value: note)
        .task { await askIfNeeded() }
        // the webcam feature may start for a PC at any time: the scanner gives the camera up
        .task {
            while !Task.isCancelled {
                let busy = CameraModule.shared.isCapturing
                if busy != cameraBusy { cameraBusy = busy }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
        .onChange(of: phase) { _, p in
            if p == .active { access = AVCaptureDevice.authorizationStatus(for: .video) }
        }
        .onDisappear { noteClear?.cancel() }
    }

    private func overlayText(_ s: String) -> some View {
        Text(s)
            .font(.callout)
            .foregroundStyle(.white)
            .multilineTextAlignment(.center)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.7))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private func askIfNeeded() async {
        guard access == .notDetermined else { return }
        _ = await AVCaptureDevice.requestAccess(for: .video)
        access = AVCaptureDevice.authorizationStatus(for: .video)
    }

    private func found(_ s: String) {
        guard !done else { return }
        guard let url = URL(string: s.trimmingCharacters(in: .whitespacesAndNewlines)),
              Setup.parse(url) != nil else {
            showNote(L("scanner.notTetherlyCode"))
            return
        }
        done = true
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        SetupLog.add("code read by the in-app scanner")
        Setup.shared.open(url)
        onCode(url)
    }

    private func showNote(_ s: String) {
        note = s
        noteClear?.cancel()
        noteClear = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            note = nil
        }
    }
}

/// The camera preview and QR metadata output. `running` starts and stops capture; taking the
/// view down stops it too.
private struct QRCaptureView: UIViewRepresentable {
    let running: Bool
    let onString: (String) -> Void

    func makeUIView(context: Context) -> QRPreviewView {
        let v = QRPreviewView()
        v.onString = onString
        v.setRunning(running)
        return v
    }

    func updateUIView(_ v: QRPreviewView, context: Context) {
        v.onString = onString
        v.setRunning(running)
    }

    static func dismantleUIView(_ v: QRPreviewView, coordinator: ()) {
        v.teardown()
    }
}

private final class QRPreviewView: UIView, AVCaptureMetadataOutputObjectsDelegate {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    private var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

    var onString: ((String) -> Void)?
    private let session = AVCaptureSession()
    /// startRunning and stopRunning block: they run here, in call order
    private let queue = DispatchQueue(label: "com.tetherly.dev.qrscanner")
    private var configured = false
    private var wanted = false
    private var lastString: String?
    private var lastAt = Date.distantPast
    private var observers: [NSObjectProtocol] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        preview.videoGravity = .resizeAspectFill
        preview.session = session
        let nc = NotificationCenter.default
        // belt and braces next to the scene phase: never capture in the background
        observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopSession() }
        })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        for o in observers { NotificationCenter.default.removeObserver(o) }
    }

    func setRunning(_ on: Bool) {
        // the webcam feature has the camera: never start next to it
        let on = on && !CameraModule.shared.isCapturing
            && UIApplication.shared.applicationState != .background
        guard on != wanted else { return }
        wanted = on
        if on {
            lastString = nil
            let s = session
            let needsConfig = !configured
            configured = true
            queue.async { [self] in
                if needsConfig { Self.configure(s, delegate: self) }
                if !s.isRunning { s.startRunning() }
            }
        } else {
            stopSession()
        }
    }

    func teardown() {
        onString = nil
        stopSession()
    }

    private func stopSession() {
        wanted = false
        let s = session
        queue.async { if s.isRunning { s.stopRunning() } }
    }

    /// On `queue`: the back camera in, QR metadata out (no video data output, no encoder).
    private nonisolated static func configure(_ session: AVCaptureSession, delegate: AVCaptureMetadataOutputObjectsDelegate) {
        session.beginConfiguration()
        let cam = backCamera()
        guard let cam, let input = try? AVCaptureDeviceInput(device: cam), session.canAddInput(input) else {
            session.commitConfiguration()
            return
        }
        session.addInput(input)
        // full HD: a code across the room still has enough pixels per module
        if session.canSetSessionPreset(.hd1920x1080) {
            session.sessionPreset = .hd1920x1080
        } else if session.canSetSessionPreset(.high) {
            session.sessionPreset = .high
        }
        let out = AVCaptureMetadataOutput()
        if session.canAddOutput(out) {
            session.addOutput(out)
            out.setMetadataObjectsDelegate(delegate, queue: .main)
            if out.availableMetadataObjectTypes.contains(.qr) { out.metadataObjectTypes = [.qr] }
            // whole frame, including what the square preview crops off
            out.rectOfInterest = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        session.commitConfiguration()
        // the active format is settled after commit: tune focus and zoom against it
        tune(cam)
    }

    /// The back camera that focuses closest: a virtual multi-camera device switches to the
    /// ultra wide (macro) by itself when the phone is held near the screen.
    private nonisolated static func backCamera() -> AVCaptureDevice? {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInTripleCamera, .builtInDualWideCamera, .builtInDualCamera, .builtInWideAngleCamera],
            mediaType: .video, position: .back
        ).devices.first ?? AVCaptureDevice.default(for: .video)
    }

    /// Continuous near-range autofocus and exposure, and a slight zoom so a code on a laptop
    /// screen fills more of the frame without the phone having to come close.
    private nonisolated static func tune(_ cam: AVCaptureDevice) {
        guard (try? cam.lockForConfiguration()) != nil else { return }
        defer { cam.unlockForConfiguration() }
        if cam.isFocusModeSupported(.continuousAutoFocus) { cam.focusMode = .continuousAutoFocus }
        // smooth focus is for recording: it slows refocusing, which delays a read
        if cam.isSmoothAutoFocusSupported { cam.isSmoothAutoFocusEnabled = false }
        // screen codes sit 15 to 60 cm away: keep the focus search in the near range
        if cam.isAutoFocusRangeRestrictionSupported { cam.autoFocusRangeRestriction = .near }
        if cam.isFocusPointOfInterestSupported { cam.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
        if cam.isExposureModeSupported(.continuousAutoExposure) { cam.exposureMode = .continuousAutoExposure }
        if cam.isExposurePointOfInterestSupported { cam.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }

        // a virtual device's 1x is its widest lens: the wide lens starts at the first switch-over
        let wide = cam.isVirtualDevice
            ? (cam.virtualDeviceSwitchOverVideoZoomFactors.first.map { CGFloat(truncating: $0) } ?? 1)
            : 1
        var zoom = wide * 1.5
        // never zoom so far that a code at the closest focus distance no longer fits (Apple's
        // AVCamBarcode rule: a 20 mm code must fit the short side of the frame at that distance)
        let minFocusMM = Float(cam.minimumFocusDistance)
        if minFocusMM > 0 {
            let dims = CMVideoFormatDescriptionGetDimensions(cam.activeFormat.formatDescription)
            let shortSide = Float(min(dims.width, dims.height)) / Float(max(dims.width, dims.height))
            let fov = cam.activeFormat.videoFieldOfView * shortSide * .pi / 180 / Float(wide)
            let fitDistance = 20 / tan(fov / 2) / 2
            if fitDistance < minFocusMM {
                zoom = max(zoom, wide * CGFloat(minFocusMM / fitDistance))
            }
        }
        zoom = min(zoom, wide * 2, cam.activeFormat.videoMaxZoomFactor)
        zoom = max(zoom, cam.minAvailableVideoZoomFactor)
        cam.videoZoomFactor = zoom
    }

    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        MainActor.assumeIsolated {
            guard wanted,
                  let s = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first
            else { return }
            // the same code stays in frame: read it once every couple of seconds
            if s == lastString && Date().timeIntervalSince(lastAt) < 2 { return }
            lastString = s
            lastAt = Date()
            if let u = URL(string: s), Setup.parse(u) != nil {
                // a setup code: the camera stops at once
                stopSession()
            }
            onString?(s)
        }
    }
}
