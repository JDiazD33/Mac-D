import AVFoundation
import SwiftUI
import UIKit

/// Scans QR codes with the back camera and reports each distinct string on the main actor.
/// It asks for camera access when needed and explains when the camera is unavailable or denied.
struct QRCodeScannerView: View {
    let codeRejected: Bool
    var rejectionMessage: LocalizedStringKey = "Este código no es de Mac D."
    let onCode: @MainActor (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var phase = Phase.checking
    @State private var camera = CameraSession()
    @State private var receiver = CodeReceiver()

    private enum Phase {
        case checking, scanning, denied, unavailable
    }

    var body: some View {
        Group {
            switch phase {
            case .checking:
                ProgressView("Preparando la cámara…")
            case .scanning:
                scanner
            case .denied:
                cameraStatus(
                    "Permite el acceso a la cámara",
                    message: "Autoriza a Mac D a usar la cámara en Ajustes."
                ) {
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    } label: {
                        Text("Abrir Ajustes")
                            .foregroundStyle(colorScheme == .dark ? .black : .white)
                    }
                    .buttonStyle(.borderedProminent)
                }
            case .unavailable:
                cameraStatus(
                    "Cámara no disponible",
                    message: "Mac D necesita una cámara trasera para escanear el código."
                ) {
                    EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Runs on appear and on every scene change, so a permission granted in Ajustes applies when the app returns.
        .task(id: scenePhase) {
            switch scenePhase {
            case .active:
                phase = await resolvePhase()
                // A view that disappeared during setup must not start the camera off screen.
                if phase == .scanning, !Task.isCancelled {
                    camera.start()
                }
            case .background:
                camera.stop()
            default:
                break
            }
        }
        .onDisappear { camera.stop() }
    }

    private var scanner: some View {
        GeometryReader { viewport in
            let isWide = viewport.size.width > viewport.size.height
            let layout = isWide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))

            layout {
                cameraPreview

                ViewThatFits(in: .vertical) {
                    scannerInstructions
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        scannerInstructions
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
                .frame(width: isWide ? viewport.size.width * 0.42 : viewport.size.width)
                .frame(maxHeight: isWide ? viewport.size.height : viewport.size.height * 0.45)
                .layoutPriority(1)
            }
        }
    }

    private var cameraPreview: some View {
        GeometryReader { region in
            let side = min(320, min(region.size.width, region.size.height) * 0.8)
            RoundedRectangle(cornerRadius: min(24, side / 8))
                .strokeBorder(.white, lineWidth: 3)
                .shadow(color: .black.opacity(0.75), radius: 2)
                .frame(width: side, height: side)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityHidden(true)
        }
        .background {
            CameraPreview(session: camera.session, receiver: receiver, onCode: onCode)
        }
        .background(.black, ignoresSafeAreaEdges: [])
        .clipped()
    }

    private var scannerInstructions: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Apunta al código que muestra tu Mac.")
            if codeRejected {
                Label {
                    Text(rejectionMessage)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                }
                .font(.subheadline.weight(.semibold))
            }
        }
        .frame(maxWidth: 400, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
    }

    private func resolvePhase() async -> Phase {
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else { return .denied }
        return await camera.configure(delegate: receiver) ? .scanning : .unavailable
    }

    private func cameraStatus<Actions: View>(
        _ title: LocalizedStringKey,
        message: LocalizedStringKey,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        ScrollView {
            ContentUnavailableView {
                Label(title, systemImage: "camera")
            } description: {
                Text(message)
            } actions: {
                actions()
            }
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
    }
}

/// Shows the live camera image and keeps `receiver` pointed at the latest `onCode`.
private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let receiver: CodeReceiver
    let onCode: @MainActor (String) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        view.isAccessibilityElement = true
        view.accessibilityLabel = "Vista de la cámara para escanear el código"
        receiver.onCode = onCode
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        receiver.onCode = onCode
    }
}

/// A UIKit view backed by the preview layer, so the camera image always fills its bounds.
private final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }
}

/// Receives detections on the main queue and forwards a value only when it differs from the last one.
@MainActor
private final class CodeReceiver: NSObject, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: @MainActor (String) -> Void = { _ in }
    private var lastValue: String?

    // The output delivers on the main queue set in CameraSession.configure, so the main actor is the current executor.
    nonisolated func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        let code = metadataObjects
            .compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
            .first
        MainActor.assumeIsolated {
            guard let code, code != lastValue else { return }
            lastValue = code
            onCode(code)
        }
    }
}

/// Owns the capture session. AVFoundation objects are not Sendable, so the session is configured,
/// started and stopped only on `queue`. The preview layer is the one main-thread user: it attaches `session`.
private final class CameraSession: @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "com.macd.client.qr-scanner")
    private var isConfigured = false  // read and written only on `queue`

    /// Returns false when there is no back camera or the session cannot use it.
    func configure(delegate: CodeReceiver) async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.configureOnQueue(delegate: delegate))
            }
        }
    }

    func start() {
        queue.async {
            guard self.isConfigured, !self.session.isRunning else { return }
            self.session.startRunning()
        }
    }

    func stop() {
        queue.async {
            guard self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    private func configureOnQueue(delegate: CodeReceiver) -> Bool {
        if isConfigured { return true }
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: device) else { return false }
        let output = AVCaptureMetadataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { return false }

        session.beginConfiguration()
        session.addInput(input)
        session.addOutput(output)
        output.setMetadataObjectsDelegate(delegate, queue: .main)
        output.metadataObjectTypes = [.qr]
        session.commitConfiguration()
        isConfigured = true
        return true
    }
}
