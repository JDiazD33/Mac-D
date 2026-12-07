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
        if let address = state.address, !interfaces.contains(where: { $0.address == address }) {
            stop(with: .addressUnavailable)
        }
    }

    func start(at address: DirectAddress) {
        guard state.address == nil else { return }
        refreshAddresses()
        guard interfaces.contains(where: { $0.address == address }) else {
            state = .addressUnavailable
            return
        }
        state = .starting(address)
        preparation = Task {
            let host = await pairing.prepareHost(displayName: MacAdvertisement.computerName)
            guard !Task.isCancelled else { return }
            preparation = nil
            guard let host else {
                state = .identityFailed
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
        self.state = state
        pairing.setAccepting(false, via: .direct)
        previous?.cancel()
    }
}

struct DirectAccessSettings: View {
    let access: MacDirectAccess
    @State private var selected: DirectAddress.LocalInterface?

    var body: some View {
        Section("Acceso por dirección") {
            Text("Para conectarte desde otro Wi‑Fi, conecta la Mac y el iPhone a la misma VPN privada, como Tailscale o WireGuard. Selecciona la IP que la VPN asigna a esta Mac.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let address = access.state.address {
                LabeledContent("Dirección para el iPhone") {
                    Text(verbatim: address.description)
                        .monospaced()
                        .textSelection(.enabled)
                }
                HStack {
                    if case .starting = access.state {
                        ProgressView().controlSize(.small).accessibilityLabel("Activando acceso por dirección")
                    } else {
                        Button("Copiar dirección") { copy(address) }
                    }
                    Button("Desactivar acceso", action: access.stop)
                }
            } else {
                if access.interfaces.isEmpty {
                    Text("No hay IP privadas disponibles. Conecta la VPN y vuelve a buscar.")
                        .foregroundStyle(.secondary)
                } else {
                    Picker("IP de esta Mac", selection: $selected) {
                        ForEach(access.interfaces, id: \.self) { item in
                            Text(verbatim: "\(item.address.host) · \(item.name)").tag(Optional(item))
                        }
                    }
                }
                HStack {
                    Button("Activar acceso por dirección") {
                        if let selected { access.start(at: selected.address) }
                    }
                    .disabled(selected == nil)
                    Button("Actualizar direcciones", action: access.refreshAddresses)
                }
                if let failure {
                    Label(failure, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Si sales de Mac D o la Mac pierde la IP elegida, vuelve a activar el acceso aquí.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear(perform: access.refreshAddresses)
        .onChange(of: access.interfaces, initial: true) { _, interfaces in
            if let selected, interfaces.contains(selected) { return }
            selected = interfaces.first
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
