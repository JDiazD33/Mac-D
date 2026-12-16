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
        MenuBarExtra {
            CompanionStatusView(advertisement: advertisement, direct: direct, pairing: pairing, onQuit: quit)
        } label: {
            let connected = pairing.videoState.sessionID != nil
            Label(connected ? "Mac D · iPhone conectado" : "Mac D",
                  systemImage: connected ? "iphone.gen3.radiowaves.left.and.right" : "laptopcomputer.and.iphone")
                .labelStyle(.iconOnly)
                .symbolRenderingMode(.monochrome)
        }
        .menuBarExtraStyle(.window)

        Window("Ajustes de Mac D", id: CompanionDetailsView.windowID) {
            CompanionDetailsView(pairing: pairing, onRelaunch: relaunch)
        }
        .defaultSize(width: 460, height: 410)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        Window("Desde otra red", id: DirectAccessSettings.windowID) {
            DirectAccessSettings(access: direct)
        }
        .defaultSize(width: 460, height: 490)
        .windowResizability(.contentMinSize)
        .restorationBehavior(.disabled)
        .defaultLaunchBehavior(.suppressed)

        Window("Conectar un iPhone", id: PairingWindow.id) {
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

    /// Reopens this same copy of Mac D once the current process has exited, so macOS
    /// reads the screen recording permission again.
    private func relaunch() {
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        do {
            try reopen.run()
        } catch {
            return
        }
        quit()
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
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(.linearGradient(colors: [.teal, .indigo], startPoint: .topLeading,
                                                endPoint: .bottomTrailing), in: .rect(cornerRadius: 11))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Mac D")
                        .font(.title3.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: MacAdvertisement.computerName)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button("Ajustes", systemImage: "gearshape") { open(CompanionDetailsView.windowID) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .font(.title3)
                    .help("Permisos y iPhones emparejados")
            }

            if pairing.videoState.sessionID != nil {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                        .font(.title2)
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                    HostVideoSessionStatusView(
                        state: pairing.videoState,
                        deviceName: pairing.connectedDeviceName,
                        onDisconnect: pairing.disconnectSession
                    )
                }
            } else if pairing.videoState.phase == .interrupted {
                Label("Conexión interrumpida", systemImage: "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: 0) {
                HStack {
                    route("Misma red", icon: "wifi", subtitle: localStatus, active: advertisement.state.isVisible)
                    Spacer()
                    Toggle("Hacer visible", isOn: Binding(
                        get: { advertisement.state.isActive },
                        set: { visible in
                            if visible { advertisement.start() } else { advertisement.stop() }
                        }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .help(advertisement.state.isActive ? "Dejar de anunciar en la red local" : "Hacer visible en la red local")
                }
                .padding(12)

                Divider().padding(.leading, 46)

                Button {
                    open(DirectAccessSettings.windowID)
                } label: {
                    HStack {
                        route("Desde otra red", icon: "globe", subtitle: directStatus,
                              active: direct.state.readyAddress != nil)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.bold())
                            .foregroundStyle(.secondary)
                    }
                    .padding(12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 13))

            if let permissionHint {
                Button {
                    open(CompanionDetailsView.windowID)
                } label: {
                    Label(permissionHint, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .buttonStyle(.borderless)
            }

            if pairing.videoState.sessionID == nil, advertisement.state.isVisible || direct.state.readyAddress != nil {
                Button {
                    open(PairingWindow.id)
                } label: {
                    Label("Emparejar un iPhone", systemImage: "qrcode")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }

            Button("Salir de Mac D", systemImage: "power", action: onQuit)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 324, alignment: .leading)
        .onAppear {
            pairing.refreshPermissions()
            direct.refreshAddresses()
        }
    }

    private func route(_ title: LocalizedStringKey, icon: String, subtitle: LocalizedStringKey, active: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(active ? Color.accentColor : .secondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                Text(subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var localStatus: LocalizedStringKey {
        switch advertisement.state {
        case .hidden: "Hacer visible para el iPhone"
        case .visible(let name): "Visible como «\(name)»"
        case .permissionDenied, .failed, .identityFailed: advertisement.state.message
        case .starting, .waiting: advertisement.state.title
        }
    }

    private var directStatus: LocalizedStringKey {
        switch direct.state {
        case .off: "Configurar acceso remoto"
        case .starting: "Activando acceso…"
        case .ready: direct.usesTunnel ? "Activo · Mostrar QR" : "Activo por IP local · Ver detalles"
        case .addressUnavailable, .listenerFailed, .identityFailed: "Acceso inactivo · Revisar"
        }
    }

    private var permissionHint: LocalizedStringKey? {
        guard advertisement.state.isActive || direct.state.address != nil else { return nil }
        if !pairing.liveSessionsEnabled { return "Video en vivo desactivado en esta versión" }
        if !pairing.canCaptureScreen { return "Permite la grabación de pantalla" }
        if !pairing.canPublishEvents { return "Activa Accesibilidad para controlar la Mac" }
        return nil
    }

    private func open(_ windowID: String) {
        openWindow(id: windowID)
        NSApplication.shared.activate()
    }
}

private struct CompanionDetailsView: View {
    static let windowID = "companion-details"

    let pairing: PairingController
    let onRelaunch: () -> Void
    /// The only row that shows its revocation confirmation.
    @State private var confirmingRevocation: IdentityFingerprint?
    /// The row whose revocation is in flight. Every revoke button is disabled meanwhile.
    @State private var revokingFingerprint: IdentityFingerprint?
    @State private var failedRevocation: IdentityFingerprint?

    var body: some View {
        Form {
            Section("Permisos") {
                if !pairing.liveSessionsEnabled {
                    Label("Esta versión permite emparejar. El video y el control requieren la sesión en vivo de desarrollo.",
                          systemImage: "info.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                permissionRow("Grabación de pantalla", granted: pairing.canCaptureScreen, pane: "Privacy_ScreenCapture") {
                    // Adds Mac D to the list in System Settings and shows the system prompt the first time.
                    _ = CGRequestScreenCaptureAccess()
                }
                permissionRow("Accesibilidad", granted: pairing.canPublishEvents, pane: "Privacy_Accessibility") {
                    _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                }

                if !pairing.canCaptureScreen {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Si ya activaste Grabación de pantalla, macOS solo lo aplica al reabrir Mac D.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Reiniciar Mac D", systemImage: "arrow.clockwise", action: onRelaunch)
                    }
                }
            }

            Section("iPhones emparejados") {
                if pairing.pairedDevices.isEmpty {
                    Label("Ningún iPhone emparejado", systemImage: "iphone")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(pairing.pairedDevices) { device in
                        pairedDeviceRow(device)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 415, minHeight: 310)
        .onAppear {
            pairing.refreshPermissions()
            pairing.reloadPairedDevices()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pairing.refreshPermissions()
        }
    }

    private func permissionRow(
        _ title: LocalizedStringKey,
        granted: Bool,
        pane: String,
        register: @escaping () -> Void
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: 10) {
                if granted {
                    Label("Concedido", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Button(granted ? "Revisar" : "Permitir", systemImage: "arrow.up.right.square") {
                    if !granted { register() }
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
            HStack(spacing: 10) {
                Image(systemName: "iphone")
                    .font(.title2)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: device.name)
                        .fontWeight(.medium)
                        .lineLimit(2)
                    Text(device.fingerprint.displayString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                Spacer()
                if confirmingRevocation != device.fingerprint {
                    Button("Revocar…") { beginRevocation(of: device) }
                        .disabled(revokingFingerprint != nil)
                }
            }

            if confirmingRevocation == device.fingerprint {
                Text(verbatim: "¿Revocar «\(device.name)»? Tendrá que emparejarse de nuevo.")
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button("Cancelar", action: cancelRevocation)
                    Button("Revocar", role: .destructive) { performRevocation(of: device) }
                }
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
