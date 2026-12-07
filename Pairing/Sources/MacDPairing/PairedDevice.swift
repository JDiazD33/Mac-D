import Foundation
import Synchronization

/// A peer whose identity was approved during pairing. The Mac stores iPhones and the iPhone stores Macs.
public struct PairedDevice: Codable, Hashable, Sendable, Identifiable {
    public var id: IdentityFingerprint { fingerprint }
    public let fingerprint: IdentityFingerprint
    /// Display name only. Trust always comes from the fingerprint.
    public var name: String
    public let pairedAt: Date
    /// On the iPhone, the saved TCP destination for this fingerprint.
    public var directAddress: DirectAddress?

    public init(fingerprint: IdentityFingerprint, name: String, pairedAt: Date, directAddress: DirectAddress? = nil) {
        self.fingerprint = fingerprint
        self.name = name
        self.pairedAt = pairedAt
        self.directAddress = directAddress
    }

    /// Sorts by name, then by pairing date.
    public static func displayOrder(_ lhs: PairedDevice, _ rhs: PairedDevice) -> Bool {
        switch lhs.name.localizedStandardCompare(rhs.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.pairedAt < rhs.pairedAt
        }
    }
}

/// Trusted peers, one record per identity, so revoking a device (task 2.4) removes a single record.
public protocol PairedDeviceStore: Sendable {
    /// Every record, in `PairedDevice.displayOrder`.
    func devices() throws -> [PairedDevice]
    func device(with fingerprint: IdentityFingerprint) throws -> PairedDevice?
    /// Inserts the record or replaces the one with the same fingerprint.
    func save(_ device: PairedDevice) throws
    /// Removes the record if it exists. Removing a missing record is not an error.
    func remove(_ fingerprint: IdentityFingerprint) throws
}

/// Volatile store for tests and DEBUG runs.
public final class InMemoryPairedDeviceStore: PairedDeviceStore {
    private let storage: Mutex<[IdentityFingerprint: PairedDevice]>

    public init(_ devices: [PairedDevice] = []) {
        storage = Mutex(Dictionary(devices.map { ($0.fingerprint, $0) }, uniquingKeysWith: { _, last in last }))
    }

    public func devices() -> [PairedDevice] {
        storage.withLock { Array($0.values) }.sorted(by: PairedDevice.displayOrder)
    }

    public func device(with fingerprint: IdentityFingerprint) -> PairedDevice? {
        storage.withLock { $0[fingerprint] }
    }

    public func save(_ device: PairedDevice) {
        storage.withLock { $0[device.fingerprint] = device }
    }

    public func remove(_ fingerprint: IdentityFingerprint) {
        _ = storage.withLock { $0.removeValue(forKey: fingerprint) }
    }
}
