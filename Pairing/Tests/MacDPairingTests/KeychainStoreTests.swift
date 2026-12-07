import CryptoKit
import Foundation
import Security
import Testing
@testable import MacDPairing

/// Raw keychain access, so tests can look at and plant items without going through the stores.
private enum RawKeychain {
    static func query(service: String, account: String?) -> [CFString: Any] {
        var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        if let account { query[kSecAttrAccount] = account }
        return query
    }

    @discardableResult
    static func add(service: String, account: String, data: Data) -> OSStatus {
        var item = query(service: service, account: account)
        item[kSecValueData] = data
        return SecItemAdd(item as CFDictionary, nil)
    }

    static func attributes(service: String, account: String) -> [String: Any]? {
        var query = query(service: service, account: account)
        query[kSecReturnAttributes] = true
        query[kSecAttrSynchronizable] = kSecAttrSynchronizableAny
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? [String: Any]
    }

    static func data(service: String, account: String) -> Data? {
        var query = query(service: service, account: account)
        query[kSecReturnData] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func count(service: String) -> Int {
        var query = query(service: service, account: nil)
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitAll
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return 0 }
        return (result as? [[String: Any]])?.count ?? 0
    }
}

@Suite("Identity in the keychain", .serialized)
struct KeychainIdentityStoreTests {
    @Test("Nothing is stored until an identity is created")
    func loadWithoutItem() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        #expect(try KeychainIdentityStore(configuration: configuration).load() == nil)
    }

    @Test("The identity persists across reloads, also from a new store")
    func persists() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainIdentityStore(configuration: configuration)
        let created = try store.loadOrCreate()
        #expect(try store.loadOrCreate().fingerprint == created.fingerprint)
        #expect(try store.load()?.fingerprint == created.fingerprint)
        #expect(try KeychainIdentityStore(configuration: configuration).load()?.fingerprint == created.fingerprint)
    }

    @Test("Deleting the identity gives a new one next time")
    func deleteGivesNewIdentity() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainIdentityStore(configuration: configuration)
        let first = try store.loadOrCreate()
        try store.delete()
        #expect(try store.load() == nil)
        let second = try store.loadOrCreate()
        #expect(second.fingerprint != first.fingerprint)
        #expect(try store.load()?.fingerprint == second.fingerprint)
    }

    @Test("Deleting when there is nothing is not an error")
    func deleteMissing() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainIdentityStore(configuration: configuration)
        try store.delete()
        try store.delete()
    }

    @Test("The common name only changes the certificate, not the identity")
    func commonName() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainIdentityStore(configuration: configuration)
        let named = try store.loadOrCreate(commonName: "Mac D QA")
        let renamed = try #require(try store.load(commonName: "Otro nombre"))
        #expect(named.fingerprint == renamed.fingerprint)
        #expect(SecCertificateCopySubjectSummary(named.certificate) as String? == "Mac D QA")
        #expect(SecCertificateCopySubjectSummary(renamed.certificate) as String? == "Otro nombre")
        #expect(SecCertificateCopySubjectSummary(try #require(try store.load()).certificate) as String? == "Mac D")
    }

    @Test("The item is a local generic password holding the raw private key")
    func itemLayout() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let identity = try KeychainIdentityStore(configuration: configuration).loadOrCreate()
        let service = "\(configuration.service).identity"

        let attributes = try #require(RawKeychain.attributes(service: service, account: "p256-private-key"))
        #expect(attributes[kSecAttrLabel as String] as? String == "Mac D identity")
        #expect(attributes[kSecAttrService as String] as? String == service)
        #expect(attributes[kSecAttrAccount as String] as? String == "p256-private-key")
        #expect((attributes[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue != true)

        let data = try #require(RawKeychain.data(service: service, account: "p256-private-key"))
        #expect(data.count == 32)
        let key = try P256.Signing.PrivateKey(rawRepresentation: data)
        #expect(IdentityFingerprint(publicKey: key.publicKey) == identity.fingerprint)
        #expect(RawKeychain.count(service: service) == 1)
        #expect(RawKeychain.count(service: configuration.service) == 0)
    }

    @Test("Data that is not a key is reported, never replaced")
    func corruptItem() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let service = "\(configuration.service).identity"
        #expect(RawKeychain.add(service: service, account: "p256-private-key", data: Data("not a key".utf8)) == errSecSuccess)
        let store = KeychainIdentityStore(configuration: configuration)
        #expect(throws: KeychainError.corruptItem) { try store.load() }
        #expect(throws: KeychainError.corruptItem) { try store.loadOrCreate() }
        #expect(RawKeychain.data(service: service, account: "p256-private-key") == Data("not a key".utf8))

        // Deleting is the way out: it makes room for a new identity.
        try store.delete()
        #expect(try store.load() == nil)
        _ = try store.loadOrCreate()
    }

    @Test("A key of the wrong size is corrupt too")
    func wrongSizeKey() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        RawKeychain.add(service: "\(configuration.service).identity", account: "p256-private-key", data: Data(repeating: 1, count: 31))
        #expect(throws: KeychainError.corruptItem) { try KeychainIdentityStore(configuration: configuration).load() }
    }

    @Test("When another instance stores a key first, that key wins")
    func duplicateRace() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let service = "\(configuration.service).identity"
        let rival = P256.Signing.PrivateKey()
        let store = KeychainIdentityStore(configuration: configuration)

        let identity = try store.loadOrCreate(commonName: "Mac D") {
            // Runs between the read that found nothing and the add.
            #expect(RawKeychain.add(service: service, account: "p256-private-key", data: rival.rawRepresentation) == errSecSuccess)
        }
        #expect(identity.fingerprint == IdentityFingerprint(publicKey: rival.publicKey))
        #expect(try store.load()?.fingerprint == identity.fingerprint)
        #expect(RawKeychain.count(service: service) == 1)
    }

    @Test("Services do not share identities")
    func isolation() throws {
        let first = uniqueKeychainConfiguration()
        let second = uniqueKeychainConfiguration()
        defer { cleanUp(first); cleanUp(second) }
        let firstIdentity = try KeychainIdentityStore(configuration: first).loadOrCreate()
        let secondIdentity = try KeychainIdentityStore(configuration: second).loadOrCreate()
        #expect(firstIdentity.fingerprint != secondIdentity.fingerprint)

        try KeychainIdentityStore(configuration: first).delete()
        #expect(try KeychainIdentityStore(configuration: first).load() == nil)
        #expect(try KeychainIdentityStore(configuration: second).load()?.fingerprint == secondIdentity.fingerprint)
    }

    @Test("The identity and the paired devices of one service do not touch each other")
    func separateFromPairedDevices() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let identityStore = KeychainIdentityStore(configuration: configuration)
        let deviceStore = KeychainPairedDeviceStore(configuration: configuration)
        let identity = try identityStore.loadOrCreate()
        try deviceStore.save(PairedDevice(fingerprint: makeFingerprint(1), name: "iPhone", pairedAt: Date()))

        try deviceStore.removeAll()
        #expect(try identityStore.load()?.fingerprint == identity.fingerprint)
        try deviceStore.save(PairedDevice(fingerprint: makeFingerprint(1), name: "iPhone", pairedAt: Date()))
        try identityStore.delete()
        #expect(try deviceStore.devices().count == 1)
    }

    @Test("The login keychain is the default on macOS and the data protection keychain on iOS")
    func appConfiguration() {
        let configuration = KeychainConfiguration.app(service: "com.macd.host")
        #expect(configuration.service == "com.macd.host")
        #if os(macOS)
        #expect(!configuration.usesDataProtectionKeychain)
        #else
        #expect(configuration.usesDataProtectionKeychain)
        #endif
    }

    @Test("Asking for the data protection keychain is honoured: without an entitlement macOS refuses")
    func dataProtectionKeychain() throws {
        #if os(macOS)
        let configuration = KeychainConfiguration(service: "com.macd.tests.\(UUID().uuidString)", usesDataProtectionKeychain: true)
        defer { cleanUp(configuration) }
        do {
            // An unsigned test runner has no keychain access group, so the system answers -34018.
            // A signed one may succeed; either way nothing must end up in the login keychain.
            _ = try KeychainIdentityStore(configuration: configuration).loadOrCreate()
        } catch KeychainError.unexpectedStatus(let status) {
            #expect(status == errSecMissingEntitlement)
        }
        #expect(RawKeychain.count(service: "\(configuration.service).identity") == 0)
        #endif
    }
}

@Suite("Paired devices in the keychain", .serialized)
struct KeychainPairedDeviceStoreTests {
    func device(_ seed: UInt8, name: String = "iPhone de Ana", pairedAt: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> PairedDevice {
        PairedDevice(fingerprint: makeFingerprint(seed), name: name, pairedAt: pairedAt)
    }

    @Test("A new store is empty")
    func empty() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        #expect(try store.devices().isEmpty)
        #expect(try store.device(with: makeFingerprint(1)) == nil)
    }

    @Test("A saved device comes back equal, from the list and by fingerprint")
    func saveAndLoad() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let saved = device(1, name: "iPhone de José 📱", pairedAt: Date())
        try store.save(saved)
        #expect(try store.device(with: saved.fingerprint) == saved)
        #expect(try store.devices() == [saved])
        #expect(try KeychainPairedDeviceStore(configuration: configuration).device(with: saved.fingerprint) == saved)
    }

    @Test("Dates survive exactly, including fractions of a second and extreme values")
    func exactDates() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let dates = [
            Date(),
            Date(timeIntervalSinceReferenceDate: 816_808_334.223_501),
            Date(timeIntervalSince1970: 0.1),
            Date(timeIntervalSinceReferenceDate: 1.0 / 3.0 + 700_000_000),
            Date(timeIntervalSince1970: 1_700_000_000.000_001),
            Date(timeIntervalSince1970: -1),
            .distantPast,
            .distantFuture
        ]
        for (index, date) in dates.enumerated() {
            let saved = device(UInt8(index + 1), pairedAt: date)
            try store.save(saved)
            let loaded = try #require(try store.device(with: saved.fingerprint))
            #expect(loaded == saved, "date \(date.timeIntervalSinceReferenceDate)")
            #expect(loaded.pairedAt.timeIntervalSinceReferenceDate == date.timeIntervalSinceReferenceDate)
        }
        #expect(try store.devices().count == dates.count)
    }

    @Test("Devices come back in display order: by name, then by date")
    func order() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let older = Date(timeIntervalSince1970: 1_000)
        let newer = Date(timeIntervalSince1970: 2_000)
        let saved = [
            device(1, name: "Zeta", pairedAt: older),
            device(2, name: "alpha", pairedAt: newer),
            device(3, name: "Beta", pairedAt: older),
            device(4, name: "alpha", pairedAt: older)
        ]
        for item in saved.shuffled() { try store.save(item) }
        let names = try store.devices().map { "\($0.name)@\(Int($0.pairedAt.timeIntervalSince1970))" }
        #expect(names == ["alpha@1000", "alpha@2000", "Beta@1000", "Zeta@1000"])
        #expect(try store.devices() == saved.sorted(by: PairedDevice.displayOrder))
    }

    @Test("Saving the same fingerprint again replaces the record")
    func replace() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        try store.save(device(1, name: "Antes", pairedAt: Date(timeIntervalSince1970: 1_000)))
        let replacement = device(1, name: "Después", pairedAt: Date(timeIntervalSince1970: 2_000))
        try store.save(replacement)
        #expect(try store.devices() == [replacement])
        #expect(try store.device(with: replacement.fingerprint) == replacement)

        let service = "\(configuration.service).paired-devices"
        let attributes = try #require(RawKeychain.attributes(service: service, account: replacement.fingerprint.hexString))
        #expect(attributes[kSecAttrLabel as String] as? String == "Mac D \u{00B7} Después")
        #expect(RawKeychain.count(service: service) == 1)
    }

    @Test("Each device is its own item, named by fingerprint, labelled with its name")
    func itemLayout() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let saved = device(7, name: "iPhone de Ana")
        try store.save(saved)
        let service = "\(configuration.service).paired-devices"
        let attributes = try #require(RawKeychain.attributes(service: service, account: saved.fingerprint.hexString))
        #expect(attributes[kSecAttrLabel as String] as? String == "Mac D \u{00B7} iPhone de Ana")
        #expect(attributes[kSecAttrService as String] as? String == service)
        #expect(attributes[kSecAttrAccount as String] as? String == String(repeating: "07", count: 32))
        #expect((attributes[kSecAttrSynchronizable as String] as? NSNumber)?.boolValue != true)

        let data = try #require(RawKeychain.data(service: service, account: saved.fingerprint.hexString))
        #expect(try JSONDecoder().decode(PairedDevice.self, from: data) == saved)
        #expect(RawKeychain.count(service: "\(configuration.service).identity") == 0)
    }

    @Test("Removing deletes only that device")
    func remove() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let first = device(1, name: "Uno")
        let second = device(2, name: "Dos")
        try store.save(first)
        try store.save(second)
        try store.remove(first.fingerprint)
        #expect(try store.device(with: first.fingerprint) == nil)
        #expect(try store.devices() == [second])
    }

    @Test("Removing a device that is not there is not an error")
    func removeMissing() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        try store.remove(makeFingerprint(9))
        try store.save(device(1))
        try store.remove(makeFingerprint(9))
        try store.remove(makeFingerprint(1))
        try store.remove(makeFingerprint(1))
        #expect(try store.devices().isEmpty)
    }

    @Test("Removing everything deletes every record, however many")
    func removeAll() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        try store.removeAll()
        for seed in 1...6 { try store.save(device(UInt8(seed), name: "Dispositivo \(seed)")) }
        #expect(try store.devices().count == 6)
        try store.removeAll()
        #expect(try store.devices().isEmpty)
        #expect(RawKeychain.count(service: "\(configuration.service).paired-devices") == 0)
        try store.removeAll()
    }

    @Test("Many records are all returned: the data is read one item at a time")
    func manyRecords() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let saved = (1...12).map { device(UInt8($0), name: "Dispositivo \($0)", pairedAt: Date(timeIntervalSince1970: Double($0))) }
        for item in saved { try store.save(item) }
        #expect(try store.devices() == saved.sorted(by: PairedDevice.displayOrder))
    }

    @Test("Two services never see each other's devices")
    func isolation() throws {
        let first = uniqueKeychainConfiguration()
        let second = uniqueKeychainConfiguration()
        defer { cleanUp(first); cleanUp(second) }
        let firstStore = KeychainPairedDeviceStore(configuration: first)
        let secondStore = KeychainPairedDeviceStore(configuration: second)
        try firstStore.save(device(1, name: "Primero"))
        try secondStore.save(device(2, name: "Segundo"))
        #expect(try firstStore.devices().map(\.name) == ["Primero"])
        #expect(try secondStore.devices().map(\.name) == ["Segundo"])
        #expect(try firstStore.device(with: makeFingerprint(2)) == nil)

        try firstStore.removeAll()
        #expect(try firstStore.devices().isEmpty)
        #expect(try secondStore.devices().map(\.name) == ["Segundo"])
        try secondStore.remove(makeFingerprint(1))
        #expect(try secondStore.devices().count == 1)
    }

    @Test("A record that cannot be decoded is ignored, and the others still load")
    func corruptRecord() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let good = device(1, name: "Bueno")
        try store.save(good)

        let service = "\(configuration.service).paired-devices"
        let brokenFingerprint = makeFingerprint(2)
        #expect(RawKeychain.add(service: service, account: brokenFingerprint.hexString, data: Data("{not json".utf8)) == errSecSuccess)
        let wrongShape = makeFingerprint(3)
        #expect(RawKeychain.add(service: service, account: wrongShape.hexString, data: Data(#"{"name":"x"}"#.utf8)) == errSecSuccess)
        let badFingerprint = makeFingerprint(4)
        let badJSON = #"{"fingerprint":"zz","name":"x","pairedAt":1}"#
        #expect(RawKeychain.add(service: service, account: badFingerprint.hexString, data: Data(badJSON.utf8)) == errSecSuccess)

        #expect(try store.devices() == [good])
        #expect(try store.device(with: brokenFingerprint) == nil)
        #expect(try store.device(with: wrongShape) == nil)
        #expect(try store.device(with: badFingerprint) == nil)
        #expect(try store.device(with: good.fingerprint) == good)
    }

    @Test("A record whose fingerprint differs from its account is never trusted")
    func mismatchedRecord() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let service = "\(configuration.service).paired-devices"
        let attackerRecord = device(0xA1, name: "Atacante")
        let encoded = try JSONEncoder().encode(attackerRecord)

        // A valid record planted under somebody else's account, and under an account that is no fingerprint.
        let victim = makeFingerprint(0xB2)
        #expect(RawKeychain.add(service: service, account: victim.hexString, data: encoded) == errSecSuccess)
        #expect(RawKeychain.add(service: service, account: "not-a-fingerprint", data: encoded) == errSecSuccess)
        #expect(RawKeychain.add(service: service, account: attackerRecord.fingerprint.hexString.uppercased(), data: encoded) == errSecSuccess)

        #expect(try store.device(with: victim) == nil)
        #expect(try store.device(with: attackerRecord.fingerprint) == nil)
        #expect(try store.devices().isEmpty)

        // The honest record next to them is still found.
        let honest = device(0xC3, name: "Honesto")
        try store.save(honest)
        #expect(try store.devices() == [honest])
    }

    @Test("Saving over a planted record repairs it")
    func repairPlantedRecord() throws {
        let configuration = uniqueKeychainConfiguration()
        defer { cleanUp(configuration) }
        let store = KeychainPairedDeviceStore(configuration: configuration)
        let service = "\(configuration.service).paired-devices"
        let fingerprint = makeFingerprint(5)
        #expect(RawKeychain.add(service: service, account: fingerprint.hexString, data: Data("garbage".utf8)) == errSecSuccess)
        #expect(try store.device(with: fingerprint) == nil)
        let repaired = device(5, name: "Reparado")
        try store.save(repaired)
        #expect(try store.device(with: fingerprint) == repaired)
        #expect(RawKeychain.count(service: service) == 1)
    }
}
