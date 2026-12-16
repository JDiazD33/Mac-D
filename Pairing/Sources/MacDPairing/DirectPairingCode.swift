import Foundation

/// The optional route is only a locator. Pairing still pins the original invitation's
/// fingerprint and requires approval on the Mac. Existing peers verify their stored identity.
public struct DirectPairingCode: Sendable, Equatable {
    private static let prefix = "MACD-DIRECT1:"
    public let address: DirectAddress
    public let invitation: PairingCode

    public init?(address: DirectAddress, invitation: PairingCode) {
        guard address.isPrivateIP, address.port == DirectAddress.defaultPort else { return nil }
        self.address = address
        self.invitation = invitation
    }

    public var stringValue: String {
        Self.prefix + address.host + "|" + invitation.stringValue
    }

    public init?(string: String) {
        guard string.utf8.count <= 180, string.hasPrefix(Self.prefix) else { return nil }
        let parts = string.dropFirst(Self.prefix.count).split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let address = DirectAddress(host: String(parts[0])),
              let invitation = PairingCode(string: String(parts[1])) else { return nil }
        self.init(address: address, invitation: invitation)
        guard stringValue == string else { return nil }
    }

    /// A QR cannot replace a different Mac at an already pinned address.
    public enum Destination: Equatable, Sendable {
        case verify(PairedDevice)
        case pair
        case addressInUse
    }

    public func destination(among devices: [PairedDevice]) -> Destination {
        let fingerprint = invitation.hostFingerprint
        if devices.contains(where: { $0.directAddress == address && $0.fingerprint != fingerprint }) {
            return .addressInUse
        }
        if let known = devices.first(where: { $0.fingerprint == fingerprint }) { return .verify(known) }
        return .pair
    }
}
