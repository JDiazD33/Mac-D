import Foundation

/// A status sent from the Mac over the control channel after binding both streams.
/// Pointer packets travel in the opposite direction.
public enum SessionHostStatus: UInt8, Sendable {
    case controlAvailable = 1
    case accessibilityPermissionRequired = 2
    case screenRecordingPermissionRequired = 3
    case screenSharingUnavailable = 4

    public func send(on control: AuthorizedChannelIO, timeout: TimeInterval = 10) async throws {
        try await control.write(Data([rawValue]), timeout: timeout)
    }

    /// Returns the next status or nil when the control stream ends.
    public static func read(from control: AuthorizedChannelIO, timeout: TimeInterval? = nil) async throws -> Self? {
        let bytes: Data?
        if let timeout {
            bytes = try await control.read(maximumLength: 1, timeout: timeout)
        } else {
            bytes = try await control.read(maximumLength: 1)
        }
        guard let bytes else { return nil }
        guard let byte = bytes.first, let status = Self(rawValue: byte) else {
            throw PairingError.protocolViolation
        }
        return status
    }
}
