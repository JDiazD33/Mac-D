import AppKit
import MacDPairing
import Network
import SwiftUI

@MainActor
@Observable
final class MacDirectAccess {
    enum State: Equatable {
        case off
        case starting(DirectAddress)
        case ready(DirectAddress)
        case addressUnavailable
        case listenerFailed
        case identityFailed

        var address: DirectAddress? {
            switch self {
            case .starting(let address), .ready(let address): address
            default: nil
            }
        }

        var readyAddress: DirectAddress? {
            if case .ready(let address) = self { address } else { nil }
        }
    }

    private(set) var state = State.off
    private(set) var interfaces: [DirectAddress.LocalInterface] = []
    private var activeInterface: DirectAddress.LocalInterface?
    var usesTunnel: Bool { activeInterface?.isPointToPoint == true }
    @ObservationIgnored private let pairing: PairingController
    @ObservationIgnored private let monitor = NWPathMonitor()
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var listener: NWListener?

    init(pairing: PairingController) {
        self.pairing = pairing
        monitor.pathUpdateHandler = { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAddresses() }
        }
        monitor.start(queue: .main)
    }

    deinit {
        monitor.cancel()
        listener?.cancel()
    }

    func refreshAddresses() {
        interfaces = DirectAddress.localInterfaces()
        if let activeInterface, !interfaces.contains(activeInterface) {
            stop(with: .addressUnavailable)
        }
    }

    func start(on interface: DirectAddress.LocalInterface) {
        guard state.address == nil else { return }
        refreshAddresses()
        guard interfaces.contains(interface) else {
            state = .addressUnavailable
            return
        }
        activeInterface = interface
        let address = interface.address
        state = .starting(address)
        preparation = Task {
            let host = await pairing.prepareHost(displayName: MacAdvertisement.computerName)
            guard !Task.isCancelled else { return }
            preparation = nil
            guard let host else {
                stop(with: .identityFailed)
                return
            }
            listen(at: address, with: host)
        }
    }

    func stop() {
        stop(with: .off)
    }

    private func listen(at address: DirectAddress, with host: PairingHost) {
        do {
            let candidate = try PairingHost.makeDirectListener(for: host.identity, at: address)
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                MainActor.assumeIsolated {
                    guard let self, let candidate, self.listener === candidate else {
                        connection.forceCancel()
                        return
                    }
                    self.pairing.handle(connection, with: host, via: .direct)
                }
            }
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                MainActor.assumeIsolated {
                    guard let self, let candidate, self.listener === candidate else { return }
                    switch state {
                    case .ready:
                        self.pairing.setAccepting(true, via: .direct)
                        self.state = .ready(address)
                    case .setup:
                        break
                    case .waiting, .failed, .cancelled:
                        self.stop(with: .listenerFailed)
                    @unknown default:
                        self.stop(with: .listenerFailed)
                    }
                }
            }
            listener = candidate
            candidate.start(queue: .main)
        } catch {
            stop(with: .listenerFailed)
        }
    }

    private func stop(with state: State) {
        preparation?.cancel()
        preparation = nil
        let previous = listener
        listener = nil
        activeInterface = nil
        self.state = state
        pairing.setAccepting(false, via: .direct)
        previous?.cancel()
    }
}

struct DirectAccessSettings: View {
    static let windowID = "direct-access"
    let access: MacDirectAccess
    @Environment(\.openWindow) private var openWindow
    @State private var manualSelection: DirectAddress.LocalInterface?
    @State private var choosingManually = false

    private var suggested: DirectAddress.LocalInterface? {
        .suggestedTunnel(in: access.interfaces)
    }

    private var selection: DirectAddress.LocalInterface? {
        choosingManually ? manualSelection : suggested
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "globe")
                        .font(.system(size: 32, weight: .light))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Tu Mac fuera de casa").font(.headline)
                        Text("Conéctate con datos móviles u otro Wi‑Fi. Si ambos equipos están en el mismo Wi‑Fi, basta con activar «Misma red» en el menú.")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let address = access.state.readyAddress {
                active(address)
            } else if case .starting = access.state {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Activando acceso…")
                    Spacer()
                    Button("Cancelar", action: access.stop)
                }
            } else {
                setup
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 410, minHeight: 370)
        .onAppear(perform: access.refreshAddresses)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            access.refreshAddresses()
        }
        .onChange(of: access.interfaces, initial: true) { _, interfaces in
            if interfaces.isEmpty { choosingManually = false }
            if let manualSelection, !interfaces.contains(manualSelection) { self.manualSelection = nil }
        }
    }

    @ViewBuilder
    private var setup: some View {
        Section("1. Conecta tus dos equipos") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Instala Tailscale en la Mac y el iPhone. Inicia sesión con la misma cuenta y activa la VPN en ambos. Así podrán encontrarse por Internet.")
                    .fixedSize(horizontal: false, vertical: true)
                Link("Cómo configurar Tailscale", destination: URL(string: "https://tailscale.com/docs/how-to/quickstart")!)
            }
        }

        Section("2. Activa el acceso en esta Mac") {
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !choosingManually {
                if let suggested {
                    LabeledContent("Dirección sugerida para la VPN") {
                        Text(verbatim: suggested.address.host).monospaced()
                    }
                } else {
                    Text(access.interfaces.contains(where: \.isPointToPoint)
                         ? "Hay varias direcciones posibles. Elige la que muestra tu VPN."
                         : "Aún no detectamos una VPN. Cuando esté conectada, vuelve a buscar.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !access.interfaces.isEmpty {
                DisclosureGroup("Elegir otra dirección", isExpanded: $choosingManually) {
                    Picker("Dirección de la Mac", selection: $manualSelection) {
                        Text("Seleccionar…").tag(DirectAddress.LocalInterface?.none)
                        ForEach(access.interfaces, id: \.self) { item in
                            Text(verbatim: "\(item.address.host) · \(item.name)").tag(Optional(item))
                        }
                    }
                    Text("Para WireGuard u otra VPN privada, elige la dirección que le asignó a esta Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .onChange(of: choosingManually) { _, expanded in
                    if expanded, manualSelection == nil { manualSelection = suggested }
                }
            }
            if let selection, !selection.isPointToPoint {
                Label("Parece una dirección de la red local. Es posible que solo funcione en casa.",
                      systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Volver a buscar", systemImage: "arrow.clockwise", action: access.refreshAddresses)
                Spacer()
                Button("Activar acceso") {
                    if let selection { access.start(on: selection) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection == nil)
            }
        }
    }

    @ViewBuilder
    private func active(_ address: DirectAddress) -> some View {
        Section {
            HStack {
                Label("Acceso activo", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Spacer()
                Button("Desactivar", action: access.stop)
            }
            if !access.usesTunnel {
                Label("Esta dirección puede funcionar solo en la red local.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 10) {
                Text("En el iPhone, abre Mac D y toca «Desde otra red» y «Escanear QR». Si ya guardaste esta Mac, elígela en la pantalla de inicio.")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Mostrar QR", systemImage: "qrcode") { openWindow(id: PairingWindow.id) }
                    .buttonStyle(.borderedProminent)
            }
            DisclosureGroup("Usar la dirección manualmente") {
                HStack {
                    Text(verbatim: address.description)
                        .monospaced()
                        .textSelection(.enabled)
                    Spacer()
                    Button("Copiar") { copy(address) }
                }
            }
        } footer: {
            Text("Antes de salir, prueba con los datos móviles del iPhone. La Mac debe estar despierta, desbloqueada y con Mac D abierta. Si sales de la app o cambia la dirección, vuelve a activar el acceso.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var failure: LocalizedStringKey? {
        switch access.state {
        case .addressUnavailable: "La IP seleccionada ya no está disponible. Comprueba la VPN y elige una IP."
        case .listenerFailed: "No se pudo abrir el puerto \(String(DirectAddress.defaultPort)) en esa IP. Comprueba que siga asignada a la Mac y que el puerto esté libre."
        case .identityFailed: "No se pudo preparar la identidad de la Mac. Comprueba el acceso al llavero."
        default: nil
        }
    }

    private func copy(_ address: DirectAddress) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address.description, forType: .string)
    }
}
