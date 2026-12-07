import Foundation
import Security

enum SecureRandom {
    /// Cryptographically secure bytes. `SecRandomCopyBytes` failing is not expected; the system
    /// generator is also a CSPRNG, so it is a safe fallback instead of a crash.
    static func data(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in bytes.indices {
                bytes[index] = UInt8.random(in: .min ... .max, using: &generator)
            }
        }
        return Data(bytes)
    }
}
