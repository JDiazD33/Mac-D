import Foundation

/// Time limits of a pairing. The defaults are the product values.
public struct PairingPolicy: Sendable, Equatable {
    /// How long a QR code accepts its first request.
    public var invitationLifetime: TimeInterval
    /// How long the Mac waits for a person to approve a valid request.
    public var approvalTimeout: TimeInterval
    public var handshakeTimeout: TimeInterval
    public var messageTimeout: TimeInterval
    /// Connections served at the same time. Extra connections are closed. A connection that became an
    /// authorized channel is no longer served and does not count.
    public var maximumConnections: Int
    /// Channels one paired iPhone can hold open at the same time. Another request is answered with a
    /// failure until the consumer closes one. Control and video need two; the rest leaves room for a
    /// reconnection while the old channels are still being noticed as gone.
    public var maximumChannelsPerDevice: Int

    public init(
        invitationLifetime: TimeInterval = 120,
        approvalTimeout: TimeInterval = 60,
        handshakeTimeout: TimeInterval = 10,
        messageTimeout: TimeInterval = 10,
        maximumConnections: Int = 4,
        maximumChannelsPerDevice: Int = 8
    ) {
        self.invitationLifetime = invitationLifetime
        self.approvalTimeout = approvalTimeout
        self.handshakeTimeout = handshakeTimeout
        self.messageTimeout = messageTimeout
        self.maximumConnections = maximumConnections
        self.maximumChannelsPerDevice = maximumChannelsPerDevice
    }

    public static let standard = PairingPolicy()
}

/// The QR code the Mac shows and when it stops accepting requests.
public struct PairingInvitation: Sendable, Equatable {
    public let code: PairingCode
    public let expiresAt: Date

    public init(code: PairingCode, expiresAt: Date) {
        self.code = code
        self.expiresAt = expiresAt
    }
}

/// A valid request waiting for the person at the Mac.
public struct PairingRequest: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let deviceName: String
    public let fingerprint: IdentityFingerprint
    public let verificationCode: VerificationCode
    public let deadline: Date

    public init(id: UUID, deviceName: String, fingerprint: IdentityFingerprint, verificationCode: VerificationCode, deadline: Date) {
        self.id = id
        self.deviceName = deviceName
        self.fingerprint = fingerprint
        self.verificationCode = verificationCode
        self.deadline = deadline
    }
}

/// Why the Mac turned down an attempt without asking the person.
public enum PairingRejection: Error, Sendable, Equatable {
    /// Unknown invitation, wrong proof or malformed request.
    case invalid
    /// The code expired or the pairing window closed.
    case expired
    /// The code was already presented once.
    case alreadyUsed
}

/// How a request that reached the person ended.
public enum PairingOutcome: Sendable, Equatable {
    case approved(PairedDevice)
    case rejected
    case expired
    /// The iPhone left before a decision.
    case cancelled
    /// The Mac could not save the pairing.
    case failed
}

public enum PairingHostEvent: Sendable, Equatable {
    /// The code on screen. `nil` once it was used, expired or closed.
    case invitationChanged(PairingInvitation?)
    case requestReceived(PairingRequest)
    case requestFinished(PairingRequest.ID, PairingOutcome)
    /// An attempt was turned down without asking the person.
    case attemptRejected(PairingRejection)
    /// A paired iPhone proved its identity.
    case deviceVerified(PairedDevice)
    /// The person revoked a device: its record is gone and its connections and channels were closed.
    case deviceRevoked(IdentityFingerprint)
}

/// What an authorized channel carries. The iPhone chooses it when it opens the channel.
public struct ChannelKind: RawRepresentable, Hashable, Sendable, CustomStringConvertible {
    public static let control = ChannelKind(validated: "control")
    public static let controlV2 = ChannelKind(validated: "control-v2")
    public static let controlV3 = ChannelKind(validated: "control-v3")
    public static let controlV4 = ChannelKind(validated: "control-v4")
    public static let systemAudio = ChannelKind(validated: "system-audio-v1")
    public static let video = ChannelKind(validated: "video")

    /// The kinds that carry the control stream of a session, newest first. The iPhone offers them in this
    /// order and keeps the first one the Mac accepts, so both ends settle on the newest format they share.
    /// A Mac that predates a kind closes that channel before it sends anything, which moves the iPhone on
    /// to the next one. The last kind is the original format and is never refused.
    public static let sessionControlKinds: [ChannelKind] = [.controlV4, .controlV3, .controlV2, .control]

    public let rawValue: String

    /// Lowercase ASCII letters, digits and hyphens, 1 to 32 characters.
    public init?(rawValue: String) {
        let isValid = (1...32).contains(rawValue.utf8.count) && rawValue.utf8.allSatisfy { character in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(character)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(character)
                || character == UInt8(ascii: "-")
        }
        guard isValid else { return nil }
        self.rawValue = rawValue
    }

    private init(validated rawValue: String) {
        self.rawValue = rawValue
    }

    public var description: String { rawValue }
}

/// What the iPhone learned about the Mac that answered at an endpoint.
public enum Identification: Sendable, Equatable {
    /// The Mac proved it is this paired device and still trusts this iPhone.
    case trusted(PairedDevice)
    /// The Mac proved it is this paired device but no longer trusts this iPhone: it was revoked.
    case revoked(PairedDevice)
}

/// Errors the iPhone reports. Every `PairingClient` method throws only this type.
public enum PairingError: Error, Sendable, Equatable {
    /// The Mac presented a TLS identity other than the expected one.
    case identityMismatch
    case rejected
    case expired
    case alreadyUsed
    case invalidCode
    /// The Mac does not recognize this iPhone.
    case notTrusted
    /// The Mac could not do what was asked: save the pairing, read its records, or accept another channel.
    case hostFailure
    case localNetworkDenied
    case timedOut
    case connectionFailed(String)
    case protocolViolation
}
