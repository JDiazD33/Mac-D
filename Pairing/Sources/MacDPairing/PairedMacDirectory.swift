import Foundation

/// Serializes changes to the iPhone's Keychain records, including the optional direct address.
public actor PairedMacDirectory {
    public struct Snapshot: Sendable {
        public let devices: [PairedDevice]
        public let revision: UInt64
    }

    public enum ChangeError: Error {
        case addressInUse
        case pairingChanged
    }

    private let store: any PairedDeviceStore
    private var revision: UInt64 = 0

    public init(store: any PairedDeviceStore) {
        self.store = store
    }

    public func read() throws -> Snapshot {
        Snapshot(devices: try store.devices(), revision: revision)
    }

    /// A saved address can only prove its associated fingerprint. A new address can prove any paired Mac.
    public nonisolated static func candidates(at address: DirectAddress, among devices: [PairedDevice]) -> [PairedDevice] {
        let assigned = devices.filter { $0.directAddress == address }
        return assigned.isEmpty ? devices : assigned
    }

    /// Stores an approved pairing. Re-pairing over Bonjour keeps the existing saved address.
    public func remember(_ device: PairedDevice, at address: DirectAddress?) throws -> Snapshot {
        let devices = try store.devices()
        var updated = device
        updated.directAddress = address ?? devices.first { $0.id == device.id }?.directAddress
        try checkAddress(updated.directAddress, for: updated.id, in: devices)
        return try save(updated, replacingIn: devices)
    }

    /// Call only with a record returned by a successful TLS identity check at this address.
    public func saveAddress(_ address: DirectAddress, for verified: PairedDevice) throws -> Snapshot {
        let devices = try store.devices()
        guard var device = devices.first(where: { $0.id == verified.id }), device.pairedAt == verified.pairedAt else {
            throw ChangeError.pairingChanged
        }
        try checkAddress(address, for: device.id, in: devices)
        device.directAddress = address
        return try save(device, replacingIn: devices)
    }

    public func forgetAddress(_ address: DirectAddress, of fingerprint: IdentityFingerprint) throws -> Snapshot {
        let devices = try store.devices()
        guard var device = devices.first(where: { $0.id == fingerprint }), device.directAddress == address else {
            return Snapshot(devices: devices, revision: revision)
        }
        device.directAddress = nil
        return try save(device, replacingIn: devices)
    }

    /// A late response from an earlier pairing cannot delete a record from a subsequent approval.
    public func removeRevoked(_ device: PairedDevice) throws -> Snapshot {
        let devices = try store.devices()
        guard devices.contains(where: { $0.id == device.id && $0.pairedAt == device.pairedAt }) else {
            return Snapshot(devices: devices, revision: revision)
        }
        try store.remove(device.id)
        revision += 1
        return Snapshot(devices: devices.filter { $0.id != device.id }, revision: revision)
    }

    private func checkAddress(_ address: DirectAddress?, for fingerprint: IdentityFingerprint, in devices: [PairedDevice]) throws {
        guard let address else { return }
        if devices.contains(where: { $0.id != fingerprint && $0.directAddress == address }) {
            throw ChangeError.addressInUse
        }
    }

    private func save(_ device: PairedDevice, replacingIn devices: [PairedDevice]) throws -> Snapshot {
        try store.save(device)
        revision += 1
        let updated = devices.filter { $0.id != device.id } + [device]
        return Snapshot(devices: updated.sorted(by: PairedDevice.displayOrder), revision: revision)
    }
}
