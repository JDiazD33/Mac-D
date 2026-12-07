#if os(macOS)
import Foundation
import SwiftUI

/// Displays the current video session in the Mac's menu bar panel.
public struct HostVideoSessionStatusView: View {
    private let state: VideoSessionState
    private let deviceName: String?
    private let onDisconnect: (UUID) -> Void

    /// Provide the authenticated name for the session represented by `state`.
    public init(state: VideoSessionState, deviceName: String?, onDisconnect: @escaping (UUID) -> Void) {
        self.state = state
        self.deviceName = deviceName
        self.onDisconnect = onDisconnect
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(status)
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)

            if let sessionID = state.sessionID {
                if let deviceName, !deviceName.isEmpty {
                    Text(verbatim: deviceName)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                Button("Desconectar iPhone") { onDisconnect(sessionID) }
                    .id(sessionID)
            }
        }
    }

    private var status: LocalizedStringKey {
        switch state.phase {
        case .idle: "Sin sesión de video"
        case .waitingForFirstFrame: "Esperando el primer cuadro"
        case .live: "Vista en vivo"
        case .interrupted: "Sesión de video interrumpida"
        }
    }
}
#endif
