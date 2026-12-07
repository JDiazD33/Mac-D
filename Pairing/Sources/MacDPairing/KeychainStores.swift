import CryptoKit
import Foundation
import Security

/// Where Mac D keeps its items. Each app uses its own service prefix.
public struct KeychainConfiguration: Sendable, Equatable {
    /// Prefix for `kSecAttrService`, e.g. "com.macd.host". Tests use a unique value.
    public var service: String
    /// iOS always uses the data protection keychain. On macOS it requires a provisioning profile,
    /// so the app defaults to the login keychain until signing is configured.
    public var usesDataProtectionKeychain: Bool

    public init(service: String, usesDataProtectionKeychain: Bool) {
        self.service = service
        self.usesDataProtectionKeychain = usesDataProtectionKeychain
    }

    public static func app(service: String) -> KeychainConfiguration {
        #if os(macOS)
        KeychainConfiguration(service: service, usesDataProtectionKeychain: false)
        #else
        KeychainConfiguration(service: service, usesDataProtectionKeychain: true)
        #endif
    }
}

public enum KeychainError: Error, Equatable, Sendable {
    case unexpectedStatus(OSStatus)
    case corruptItem
}

/// The generic password items of one service, with the attributes both stores share.
struct KeychainService: Sendable {
    let name: String
    let usesDataProtectionKeychain: Bool

    init(_ name: String, configuration: KeychainConfiguration) {
        self.name = name
        usesDataProtectionKeychain = configuration.usesDataProtectionKeychain
    }

    /// Matches only this service's local items. Never synchronizable, in any keychain.
    func query(account: String? = nil) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: name,
            kSecAttrSynchronizable: false
        ]
        if let account { query[kSecAttrAccount] = account }
        if usesDataProtectionKeychain { query[kSecUseDataProtectionKeychain] = true }
        return query
    }

    /// Nil when the item does not exist.
    func data(account: String) throws -> Data? {
        var query = query(account: account)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw KeychainError.corruptItem }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Accounts only. The macOS file-based keychain refuses to return data for several items at once.
    func accounts() throws -> [String] {
        var query = query()
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            let rows = result as? [[String: Any]] ?? []
            return rows.compactMap { $0[kSecAttrAccount as String] as? String }
        case errSecItemNotFound:
            return []
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    /// Returns the raw status so callers can react to `errSecDuplicateItem`.
    func add(account: String, data: Data, label: String) -> OSStatus {
        var attributes = query(account: account)
        attributes[kSecValueData] = data
        attributes[kSecAttrLabel] = label
        if usesDataProtectionKeychain {
            attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }
        return SecItemAdd(attributes as CFDictionary, nil)
    }

    func update(account: String, data: Data, label: String) -> OSStatus {
        let changes: [CFString: Any] = [kSecValueData: data, kSecAttrLabel: label]
        return SecItemUpdate(query(account: account) as CFDictionary, changes as CFDictionary)
    }

    /// Deletes one item, or every item of the service when `account` is nil. Missing items are fine.
    func delete(account: String? = nil) throws {
        // The macOS file-based keychain removes a single match per call, the data protection keychain
        // all of them. Repeating until nothing matches makes both behave the same.
        for _ in 0..<Self.deletionLimit {
            let status = SecItemDelete(query(account: account) as CFDictionary)
            if status == errSecItemNotFound { return }
            guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        }
        throw KeychainError.unexpectedStatus(errSecInternalError)
    }

    private static let deletionLimit = 10_000
}

/// Persists the device's private key. The certificate is rebuilt in memory from it.
public struct KeychainIdentityStore: Sendable {
    static let account = "p256-private-key"
    static let label = "Mac D identity"

    public let configuration: KeychainConfiguration

    public init(configuration: KeychainConfiguration) {
        self.configuration = configuration
    }

    private var service: KeychainService {
        KeychainService("\(configuration.service).identity", configuration: configuration)
    }

    /// Returns nil when no key has been stored yet.
    public func load(commonName: String = "Mac D") throws -> DeviceIdentity? {
        guard let data = try service.data(account: Self.account) else { return nil }
        guard let key = try? P256.Signing.PrivateKey(rawRepresentation: data) else {
            throw KeychainError.corruptItem
        }
        return try DeviceIdentity(privateKey: key, commonName: commonName)
    }

    /// Loads the stored key, or creates and stores one the first time.
    public func loadOrCreate(commonName: String = "Mac D") throws -> DeviceIdentity {
        try loadOrCreate(commonName: commonName, afterMissingRead: {})
    }

    /// `afterMissingRead` runs between the read and the add, where another instance could store a key.
    func loadOrCreate(commonName: String, afterMissingRead: () throws -> Void) throws -> DeviceIdentity {
        if let identity = try load(commonName: commonName) { return identity }
        try afterMissingRead()
        let key = P256.Signing.PrivateKey()
        let status = service.add(account: Self.account, data: key.rawRepresentation, label: Self.label)
        switch status {
        case errSecSuccess:
            return try DeviceIdentity(privateKey: key, commonName: commonName)
        case errSecDuplicateItem:
            // Another instance stored a key between the read and the add. Use theirs.
            guard let identity = try load(commonName: commonName) else {
                throw KeychainError.unexpectedStatus(status)
            }
            return identity
        default:
            throw KeychainError.unexpectedStatus(status)
        }
    }

    public func delete() throws {
        try service.delete(account: Self.account)
    }
}

/// One generic password item per paired device, with the fingerprint as the account.
public struct KeychainPairedDeviceStore: PairedDeviceStore {
    public let configuration: KeychainConfiguration

    public init(configuration: KeychainConfiguration) {
        self.configuration = configuration
    }

    private var service: KeychainService {
        KeychainService("\(configuration.service).paired-devices", configuration: configuration)
    }

    public func devices() throws -> [PairedDevice] {
        var devices: [PairedDevice] = []
        var seen = Set<String>()
        for account in try service.accounts() where seen.insert(account).inserted {
            if let device = try readDevice(account: account) { devices.append(device) }
        }
        return devices.sorted(by: PairedDevice.displayOrder)
    }

    public func device(with fingerprint: IdentityFingerprint) throws -> PairedDevice? {
        try readDevice(account: fingerprint.hexString)
    }

    public func save(_ device: PairedDevice) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(device)
        let account = device.fingerprint.hexString
        let label = "Mac D \u{00B7} \(device.name)"
        var status = service.add(account: account, data: data, label: label)
        if status == errSecDuplicateItem {
            status = service.update(account: account, data: data, label: label)
            if status == errSecItemNotFound {
                // Removed between the add and the update.
                status = service.add(account: account, data: data, label: label)
            }
        }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    public func remove(_ fingerprint: IdentityFingerprint) throws {
        try service.delete(account: fingerprint.hexString)
    }

    public func removeAll() throws {
        try service.delete()
    }

    /// A record that cannot be decoded, or whose fingerprint differs from its account, is never trusted.
    private func readDevice(account: String) throws -> PairedDevice? {
        guard let data = try service.data(account: account),
              let device = try? JSONDecoder().decode(PairedDevice.self, from: data),
              device.fingerprint.hexString == account else {
            return nil
        }
        return device
    }
}
