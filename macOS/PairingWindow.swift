import AppKit
import CoreImage.CIFilterBuiltins
import MacDPairing
import SwiftUI

enum PairingWindow {
    static let id = "pairing"
}

/// The authorization window. Its invitation exists only while the window is open.
struct PairingWindowView: View {
    let advertisement: MacAdvertisement
    let direct: MacDirectAccess
    let pairing: PairingController
    @Environment(\.dismissWindow) private var dismissWindow

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
            .frame(width: 340)
            // A minimized window could not show a request that arrives.
            .windowMinimizeBehavior(.disabled)
            .onChange(of: canPair, initial: true) {
                // Only an idle window asks for a code, so a Mac that blinks while a code or a
                // request is on screen does not replace it.
                guard canPair, case .idle = pairing.phase else { return }
                pairing.openInvitation()
            }
            .onChange(of: pairing.phase.pendingRequest?.id) {
                guard let request = pairing.phase.pendingRequest else { return }
                NSApplication.shared.activate()
                AccessibilityNotification.Announcement("«\(request.deviceName)» quiere emparejarse").post()
            }
            .onDisappear { pairing.closeInvitation() }
    }

    private var canPair: Bool { advertisement.state.isVisible || direct.state.readyAddress != nil }

    @ViewBuilder
    private var content: some View {
        if canPair {
            switch pairing.phase {
            case .idle:
                Button("Generar código", action: pairing.openInvitation)
                    .buttonStyle(.borderedProminent)
            case .preparing:
                // About as tall as the code, so the window does not resize when it arrives.
                ProgressView("Preparando código…")
                    .frame(maxWidth: .infinity, minHeight: 435)
            case .code(let invitation):
                codeContent(invitation)
            case .codeEnded(let end):
                codeEndedContent(end)
            case .request(let request, let isAnswered):
                requestContent(request, isAnswered: isAnswered)
            case .finished(let outcome):
                finishedContent(outcome)
            }
        } else {
            unavailableContent
        }
    }

    // MARK: States

    private var unavailableContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            if case .hidden = advertisement.state {
                Text("Haz visible esta Mac para emparejar un iPhone.")
                    .font(.headline)
            } else {
                Text(advertisement.state.title)
                    .font(.headline)
                Text(advertisement.state.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            if !advertisement.state.isActive {
                Button("Hacer visible") { advertisement.start() }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func codeContent(_ invitation: PairingInvitation) -> some View {
        let directCode = direct.state.readyAddress.flatMap {
            DirectPairingCode(address: $0, invitation: invitation.code)
        }
        return VStack(alignment: .leading, spacing: 16) {
            Text("Escanea con Mac D en tu iPhone")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                if directCode != nil {
                    Text("Para guardar el acceso remoto, toca «Desde otra red» y «Escanear QR».")
                }
                if let name = advertisement.state.visibleName {
                    Text("Para usar el mismo Wi‑Fi, elige «\(name)» y toca «Escanear código».")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            QRCodeTile(code: directCode?.stringValue ?? invitation.code.stringValue)
                .frame(maxWidth: .infinity)

            Countdown(deadline: invitation.expiresAt) { remaining in
                Text("Caduca en \(remaining) · Una sola solicitud de emparejamiento.")
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Cancelar", action: close)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func codeEndedContent(_ end: PairingController.CodeEnd) -> some View {
        let title: LocalizedStringKey = switch end {
        case .expired: "El código caducó."
        case .used: "El código ya no es válido."
        }

        return VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)
            Button("Generar otro código", action: pairing.openInvitation)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Neither button is the default action, so Return never decides for the person.
    private func requestContent(_ request: PairingRequest, isAnswered: Bool) -> some View {
        let spokenDigits = request.verificationCode.digits.map(String.init).joined(separator: " ")

        return VStack(alignment: .leading, spacing: 16) {
            Text("«\(request.deviceName)» quiere emparejarse")
                .font(.headline)
                .lineLimit(3)
                .accessibilityAddTraits(.isHeader)

            VStack(alignment: .leading, spacing: 8) {
                Text("Aprueba solo si el iPhone muestra este código:")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                Text(request.verificationCode.description)
                    .font(.system(size: 44, weight: .semibold, design: .monospaced))
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Código de verificación")
                    .accessibilityValue(spokenDigits)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Huella del iPhone: \(request.fingerprint.displayString)")
                Countdown(deadline: request.deadline) { remaining in
                    Text("Responde en \(remaining)")
                }
            }
            .font(.subheadline)
            .foregroundStyle(.secondary)

            HStack {
                Spacer()
                Button("Rechazar", action: pairing.reject)
                Button("Aprobar", action: pairing.approve)
                    .buttonStyle(.borderedProminent)
            }
            .disabled(isAnswered)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func finishedContent(_ outcome: PairingOutcome) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Label {
                Text(outcome.title)
            } icon: {
                Image(systemName: outcome.symbol)
                    .foregroundStyle(outcome.tint)
            }
            .font(.headline)
            .accessibilityAddTraits(.isHeader)

            HStack {
                Spacer()
                Button("Cerrar", action: close)
                    .keyboardShortcut(.cancelAction)
                Button("Emparejar otro iPhone", action: pairing.openInvitation)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: Actions

    private func close() {
        pairing.closeInvitation()
        dismissWindow(id: PairingWindow.id)
    }
}

private extension PairingOutcome {
    var title: LocalizedStringKey {
        switch self {
        case .approved(let device): "«\(device.name)» quedó emparejado"
        case .rejected: "Rechazaste la solicitud"
        case .expired: "La solicitud caducó"
        case .cancelled: "El iPhone canceló la solicitud"
        case .failed: "No se pudo guardar el emparejamiento"
        }
    }

    var symbol: String {
        switch self {
        case .approved: "checkmark.circle.fill"
        case .rejected: "xmark.circle.fill"
        case .expired: "clock.fill"
        case .cancelled: "iphone.slash"
        case .failed: "exclamationmark.triangle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .approved: .green
        case .failed: .orange
        case .rejected, .expired, .cancelled: .secondary
        }
    }
}

/// Reruns its content every second with the time left, as m:ss.
private struct Countdown<Content: View>: View {
    let deadline: Date
    @ViewBuilder let content: (_ remaining: String) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let seconds = max(0, Int(deadline.timeIntervalSince(context.date).rounded(.up)))
            content(String(format: "%d:%02d", seconds / 60, seconds % 60))
                .monospacedDigit()
        }
    }
}

/// The QR code as black modules on a white tile, white also in dark mode, with a four-module quiet zone.
private struct QRCodeTile: View {
    let code: String
    private let quietZone: CGFloat = 4

    var body: some View {
        if let image = Self.image(for: code) {
            let pointsPerModule = floor(280 / (CGFloat(image.width) + 2 * quietZone))
            let side = CGFloat(image.width) * pointsPerModule
            Image(image, scale: 1, label: Text("Código QR de emparejamiento"))
                .interpolation(.none)
                .resizable()
                .frame(width: side, height: side)
                .padding(quietZone * pointsPerModule)
                .background(.white, in: .rect(cornerRadius: 12))
        } else {
            Text("No se pudo generar el código QR.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
    }

    /// One pixel per module, black on white, so the view can scale by whole points per module.
    private static func image(for code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        return CIContext().createCGImage(output, from: output.extent)
    }
}
