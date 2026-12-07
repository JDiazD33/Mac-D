import AppKit
import dnssd
import MacDPairing
import MacDVideo
import Network
import SwiftUI

@main
struct MacDMacOSApp: App {
    @State private var pairing: PairingController
    @State private var advertisement: MacAdvertisement
    @State private var direct: MacDirectAccess

    init() {
        let pairing = PairingController()
        let advertisement = MacAdvertisement(pairing: pairing)
        _pairing = State(initialValue: pairing)
        _advertisement = State(initialValue: advertisement)
        _direct = State(initialValue: MacDirectAccess(pairing: pairing))
        #if DEBUG
        if CommandLine.arguments.contains("--advertise-for-testing") {
            advertisement.start(name: "Mac D QA")
        }
        #endif
    }

    var body: some Scene {
        MenuBarExtra("Mac D", systemImage: "macbook") {
            CompanionStatusView(advertisement: advertisement, direct: direct, pairing: pairing, onQuit: quit)
        }
        .menuBarExtraStyle(.window)

        Window("Ajustes de Mac D", id: CompanionDetailsView.windowID) {
            CompanionDetailsView(pairing: pairing, direct: direct, onQuit: quit)
        }
        .defaultSize(width: 420, height: 350)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        Window("Emparejar un iPhone", id: PairingWindow.id) {
            PairingWindowView(advertisement: advertisement, direct: direct, pairing: pairing)
        }
        .windowResizability(.contentSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(Self.pairingLaunchBehavior)
    }

    private func quit() {
        direct.stop()
        advertisement.stop()
        NSApplication.shared.terminate(nil)
    }

    /// The window opens only on demand. DEBUG runs can present it at launch.
    private static var pairingLaunchBehavior: SceneLaunchBehavior {
        #if DEBUG
        CommandLine.arguments.contains("--open-pairing-for-testing") ? .presented : .suppressed
        #else
        .suppressed
        #endif
    }
}

private struct CompanionStatusView: View {
    let advertisement: MacAdvertisement
    let direct: MacDirectAccess
    let pairing: PairingController
    let onQuit: () -> Void
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Mac D", systemImage: "macbook")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Ajustes…", systemImage: "gearshape", action: openDetails)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Dispositivos y permisos")
            }

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: statusSymbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(advertisement.state.isVisible ? Color.accentColor : .secondary)
                    .frame(width: 24, height: 22)
                    .accessibilityHidden(true)
                if pairing.videoState.sessionID != nil {
                    HostVideoSessionStatusView(
                        state: pairing.videoState,
                        deviceName: pairing.connectedDeviceName,
                        onDisconnect: pairing.disconnectSession
                    )
                } else {
                    availability
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 10))

            if let permissionHint {
                Button(action: openDetails) {
                    Label(permissionHint, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.borderless)
            }

            if (advertisement.state.isVisible || direct.state.readyAddress != nil), pairing.videoState.sessionID == nil {
                primaryAction("Emparejar un iPhone…", action: openPairingWindow)
            }

            VStack(alignment: .leading, spacing: 8) {
                if !advertisement.state.isActive {
                    primaryAction("Hacer visible") { advertisement.start() }
                } else {
                    Button("Dejar de anunciar") { advertisement.stop() }
                }
                if let address = direct.state.readyAddress {
                    Text("Acceso por dirección activo")
                        .font(.subheadline.weight(.medium))
                    Text(verbatim: address.description)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Button("Desactivar acceso por dirección", action: direct.stop)
                } else {
                    Button("Acceso por dirección…", systemImage: "network", action: openDetails)
                }
            }

            Divider()

            Button("Salir de Mac D", systemImage: "power", action: onQuit)
                .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 286, alignment: .leading)
        .onAppear { pairing.refreshPermissions() }
    }

    private var statusSymbol: String {
        if pairing.videoState.sessionID != nil { return "iphone" }
        switch advertisement.state {
        case .hidden: return "eye.slash"
        case .starting: return "antenna.radiowaves.left.and.right"
        case .visible: return pairing.videoState.phase == .interrupted ? "wifi.exclamationmark" : "wifi"
        case .waiting: return "wifi.exclamationmark"
        case .permissionDenied, .failed, .identityFailed: return "exclamationmark.circle"
        }
    }

    private var availability: some View {
        let state = advertisement.state
        let interrupted = state.isVisible && pairing.videoState.phase == .interrupted
        return VStack(alignment: .leading, spacing: 3) {
            Text(interrupted ? "Conexión interrumpida" : state.title)
                .font(.subheadline.weight(.semibold))
            if let detail = availabilityDetail {
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var availabilityDetail: LocalizedStringKey? {
        let state = advertisement.state
        switch state {
        case .hidden, .starting: return nil
        case .visible(let name): return "En el iPhone, elige «\(name)»."
        case .waiting, .permissionDenied, .failed, .identityFailed: return state.message
        }
    }

    private var permissionHint: LocalizedStringKey? {
        guard advertisement.state.isActive || direct.state.address != nil else { return nil }
        if !pairing.liveSessionsEnabled { return "Video en vivo desactivado" }
        if !pairing.canCaptureScreen { return "Falta Grabación de pantalla" }
        if !pairing.canPublishEvents { return "Activa Accesibilidad para usar el trackpad" }
        return nil
    }

    private func primaryAction(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
    }

    private func openDetails() {
        openWindow(id: CompanionDetailsView.windowID)
        NSApplication.shared.activate()
    }

    private func openPairingWindow() {
        openWindow(id: PairingWindow.id)
        NSApplication.shared.activate()
    }
}

private struct CompanionDetailsView: View {
    static let windowID = "companion-details"

    let pairing: PairingController
    let direct: MacDirectAccess
    let onQuit: () -> Void
    /// The only row that shows its revocation confirmation.
    @State private var confirmingRevocation: IdentityFingerprint?
    /// The row whose revocation is in flight. Every revoke button is disabled meanwhile.
    @State private var revokingFingerprint: IdentityFingerprint?
    @State private var failedRevocation: IdentityFingerprint?

    var body: some View {
        Form {
            DirectAccessSettings(access: direct)

            Section("Permisos") {
                permissionRow("Grabación de pantalla", granted: pairing.canCaptureScreen, pane: "Privacy_ScreenCapture")
                permissionRow("Accesibilidad", granted: pairing.canPublishEvents, pane: "Privacy_Accessibility")

                Button("Verificar permisos", action: pairing.refreshPermissions)
            }

            Section("iPhones emparejados") {
                if pairing.pairedDevices.isEmpty {
                    Text("Ningún iPhone emparejado")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(pairing.pairedDevices) { device in
                        pairedDeviceRow(device)
                    }
                }
            }

            Button("Salir de Mac D", action: onQuit)
                .keyboardShortcut("q")
        }
        .formStyle(.grouped)
        .frame(minWidth: 360, minHeight: 250)
        .onAppear {
            pairing.refreshPermissions()
            pairing.reloadPairedDevices()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pairing.refreshPermissions()
        }
    }

    private func permissionRow(_ title: LocalizedStringKey, granted: Bool, pane: String) -> some View {
        LabeledContent(title) {
            HStack(spacing: 10) {
                Text(granted ? "Concedido" : "Pendiente")
                    .foregroundStyle(.secondary)
                Button("Ir a Ajustes", systemImage: "arrow.up.right.square") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(pane)") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .accessibilityLabel(Text("Ir a Ajustes de \(Text(title))"))
            }
        }
    }

    @ViewBuilder
    private func pairedDeviceRow(_ device: PairedDevice) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: device.name)
                    .font(.subheadline)
                    .lineLimit(2)
                Text(device.fingerprint.displayString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)

            if confirmingRevocation == device.fingerprint {
                Text(verbatim: "¿Revocar «\(device.name)»? Tendrá que emparejarse de nuevo.")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Cancelar", action: cancelRevocation)
                    Button("Revocar", role: .destructive) { performRevocation(of: device) }
                }
                .disabled(revokingFingerprint != nil)
            } else {
                Button("Revocar…") { beginRevocation(of: device) }
                    .disabled(revokingFingerprint != nil)
            }

            if failedRevocation == device.fingerprint {
                Text(verbatim: "No se pudo revocar «\(device.name)». Inténtalo de nuevo.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func beginRevocation(of device: PairedDevice) {
        confirmingRevocation = device.fingerprint
        failedRevocation = nil
    }

    private func cancelRevocation() {
        confirmingRevocation = nil
        failedRevocation = nil
    }

    /// A failed revocation keeps its confirmation open, so «Revocar» can be pressed again.
    private func performRevocation(of device: PairedDevice) {
        guard revokingFingerprint == nil else { return }
        revokingFingerprint = device.fingerprint
        failedRevocation = nil
        Task {
            let revoked = await pairing.revoke(device)
            revokingFingerprint = nil
            if revoked {
                confirmingRevocation = nil
            } else {
                failedRevocation = device.fingerprint
            }
        }
    }
}

@MainActor
@Observable
final class MacAdvertisement {
    enum State: Equatable {
        case hidden
        case starting
        case visible(String)
        case waiting
        case permissionDenied
        case failed
        case identityFailed

        var isActive: Bool {
            switch self {
            case .starting, .visible, .waiting: true
            case .hidden, .permissionDenied, .failed, .identityFailed: false
            }
        }

        /// The Bonjour name iPhones see, once the service is registered.
        var visibleName: String? {
            if case .visible(let name) = self { name } else { nil }
        }

        var isVisible: Bool { visibleName != nil }

        var title: LocalizedStringKey {
            switch self {
            case .hidden: "Sin anuncio local"
            case .starting: "Preparando anuncio…"
            case .visible: "Visible en la red local"
            case .waiting: "Esperando la red local"
            case .permissionDenied: "Permiso de red local pendiente"
            case .failed: "No se pudo anunciar la Mac"
            case .identityFailed: "No se pudo preparar la identidad de esta Mac"
            }
        }

        var message: LocalizedStringKey {
            switch self {
            case .hidden: "Haz visible esta Mac para encontrarla desde el iPhone."
            case .starting: "Mac D está registrando el anuncio en la red."
            case .visible(let name): "El iPhone puede encontrar esta Mac como «\(name)»."
            case .waiting: "El anuncio se reanudará cuando la red esté disponible."
            case .permissionDenied: "Activa Red local para Mac D en Privacidad y seguridad de Configuración del Sistema y vuelve a intentarlo."
            case .failed: "Comprueba la conexión a la red local y vuelve a intentarlo."
            case .identityFailed: "Comprueba el acceso al llavero e inténtalo de nuevo."
            }
        }
    }

    private(set) var state = State.hidden
    @ObservationIgnored private let pairing: PairingController
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var registeredEndpoints = Set<NWEndpoint>()

    init(pairing: PairingController) {
        self.pairing = pairing
    }

    func start() {
        start(name: Self.computerName)
    }

    static var computerName: String {
        let localName = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        return localName.flatMap { (1...63).contains($0.utf8.count) ? $0 : nil } ?? "Mac D"
    }

    func start(name: String) {
        guard listener == nil, preparation == nil else { return }

        state = .starting
        preparation = Task { [self] in
            let host = await pairing.prepareHost(displayName: name)
            // `stop` cancels the task, and may already have started another one.
            guard !Task.isCancelled else { return }
            preparation = nil
            guard let host else {
                state = .identityFailed
                return
            }
            listen(name: name, host: host)
        }
    }

    func stop() {
        stop(with: .hidden)
    }

    private func listen(name: String, host: PairingHost) {
        do {
            let candidate = try NWListener(using: PairingHost.listenerParameters(for: host.identity), on: .any)
            candidate.service = NWListener.Service(name: name, type: BonjourService.type, domain: "local.")
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                MainActor.assumeIsolated {
                    guard let self, let candidate, self.listener === candidate else {
                        connection.cancel()
                        return
                    }
                    self.pairing.handle(connection, with: host, via: .bonjour)
                }
            }
            // The listener delivers callbacks serially on the main queue passed to start.
            candidate.stateUpdateHandler = { [weak self, weak candidate] _ in
                MainActor.assumeIsolated {
                    guard let self, let candidate, self.listener === candidate else { return }
                    self.refreshState(for: candidate)
                }
            }
            candidate.serviceRegistrationUpdateHandler = { [weak self, weak candidate] change in
                MainActor.assumeIsolated {
                    guard let self, let candidate, self.listener === candidate else { return }
                    switch change {
                    case .add(let endpoint): self.registeredEndpoints.insert(endpoint)
                    case .remove(let endpoint): self.registeredEndpoints.remove(endpoint)
                    @unknown default: break
                    }
                    self.refreshState(for: candidate)
                }
            }
            listener = candidate
            state = .starting
            candidate.start(queue: .main)
        } catch {
            stop(with: isPermissionError(error) ? .permissionDenied : .failed)
        }
    }

    private func refreshState(for listener: NWListener) {
        switch listener.state {
        case .setup:
            state = .starting
        case .waiting(let error):
            if isPermissionError(error) {
                stop(with: .permissionDenied)
            } else {
                pairing.setAccepting(false, via: .bonjour)
                state = .waiting
            }
        case .ready:
            pairing.setAccepting(true, via: .bonjour)
            let name = registeredEndpoints.compactMap { endpoint -> String? in
                guard case .service(let serviceName, _, _, _) = endpoint else { return nil }
                return serviceName
            }.min()
            state = name.map(State.visible) ?? .starting
            if let name { pairing.setDisplayName(name) }
        case .failed(let error):
            stop(with: isPermissionError(error) ? .permissionDenied : .failed)
        case .cancelled:
            stop(with: .failed)
        @unknown default:
            stop(with: .failed)
        }
    }

    /// Ends incoming connections and sessions accepted by the Bonjour listener.
    private func stop(with state: State) {
        pairing.setAccepting(false, via: .bonjour)
        preparation?.cancel()
        preparation = nil
        let previous = listener
        listener = nil
        registeredEndpoints.removeAll()
        self.state = state
        previous?.cancel()
    }

    private func isPermissionError(_ error: Error) -> Bool {
        guard let error = error as? NWError, case .dns(let code) = error else { return false }
        return Int(code) == Int(kDNSServiceErr_PolicyDenied)
    }
}
