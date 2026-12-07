import Foundation

/// Messages are a 4-byte big-endian length followed by JSON. Anything unknown is a protocol violation:
/// versions, purposes, statuses, channel kinds and keys that this version does not define.
enum PairingWire {
    static let version = 1
    static let headerLength = 4
    static let maximumFrameLength = 4096
    static let maximumNameLength = 64

    enum Purpose: String, Codable, Sendable {
        case pair
        case verify
        /// Asks the Mac to authorize this connection as a channel of the kind in `ClientMessage.channel`.
        case channel
    }

    enum Status: String, Codable, Sendable {
        case awaitingApproval
        case approved
        case rejected
        case expired
        case alreadyUsed
        case invalid
        case failed
        case trusted
        case notTrusted
        /// The Mac registered this connection as the channel that was asked for. Nothing else follows
        /// from the Mac: the connection now belongs to whatever runs on top of the channel.
        case authorized
    }

    /// First and only message of the iPhone.
    struct ClientMessage: Codable, Equatable, Sendable {
        var version: Int
        var purpose: Purpose
        var deviceName: String
        var invitationID: Data?
        var proof: Data?
        /// What the channel carries. Required for `channel`, forbidden for every other purpose.
        var channel: ChannelKind?

        init(purpose: Purpose, deviceName: String, invitationID: Data? = nil, proof: Data? = nil, channel: ChannelKind? = nil) {
            version = PairingWire.version
            self.purpose = purpose
            self.deviceName = deviceName
            self.invitationID = invitationID
            self.proof = proof
            self.channel = channel
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case version, purpose, deviceName, invitationID, proof, channel
        }

        init(from decoder: Decoder) throws {
            try StrictKeys.validate(decoder, allowed: CodingKeys.self)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            purpose = try container.decode(Purpose.self, forKey: .purpose)
            deviceName = try container.decode(String.self, forKey: .deviceName)
            invitationID = try container.decodeIfPresent(Data.self, forKey: .invitationID)
            proof = try container.decodeIfPresent(Data.self, forKey: .proof)
            if let rawKind = try container.decodeIfPresent(String.self, forKey: .channel) {
                guard let kind = ChannelKind(rawValue: rawKind) else {
                    throw DecodingError.dataCorruptedError(forKey: .channel, in: container, debugDescription: "Invalid channel kind")
                }
                channel = kind
            } else {
                channel = nil
            }
            // The kind belongs to the channel purpose and to no other.
            guard (purpose == .channel) == (channel != nil) else {
                throw DecodingError.dataCorruptedError(forKey: .channel, in: container, debugDescription: "The channel kind does not match the purpose")
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(version, forKey: .version)
            try container.encode(purpose, forKey: .purpose)
            try container.encode(deviceName, forKey: .deviceName)
            try container.encodeIfPresent(invitationID, forKey: .invitationID)
            try container.encodeIfPresent(proof, forKey: .proof)
            try container.encodeIfPresent(channel?.rawValue, forKey: .channel)
        }
    }

    /// Every reply of the Mac. `hostName` is its display name.
    struct HostReply: Codable, Equatable, Sendable {
        var version: Int
        var status: Status
        var hostName: String?

        init(status: Status, hostName: String? = nil) {
            version = PairingWire.version
            self.status = status
            self.hostName = hostName
        }

        private enum CodingKeys: String, CodingKey, CaseIterable {
            case version, status, hostName
        }

        init(from decoder: Decoder) throws {
            try StrictKeys.validate(decoder, allowed: CodingKeys.self)
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(Int.self, forKey: .version)
            status = try container.decode(Status.self, forKey: .status)
            hostName = try container.decodeIfPresent(String.self, forKey: .hostName)
        }
    }

    /// The JSON of a message, without the length prefix.
    static func payload<Message: Encodable>(of message: Message) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(message)
    }

    static func decodeClientMessage(_ payload: Data) throws -> ClientMessage {
        guard let message = try? JSONDecoder().decode(ClientMessage.self, from: payload), message.version == version else {
            throw TransportError.protocolViolation
        }
        return message
    }

    static func decodeHostReply(_ payload: Data) throws -> HostReply {
        guard let reply = try? JSONDecoder().decode(HostReply.self, from: payload), reply.version == version else {
            throw TransportError.protocolViolation
        }
        return reply
    }

    /// Length prefix plus payload.
    static func frame(_ payload: Data) throws -> Data {
        guard (1...maximumFrameLength).contains(payload.count) else { throw TransportError.protocolViolation }
        let length = UInt32(payload.count)
        let header = [UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
                      UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length)]
        return Data(header) + payload
    }

    /// Reads a frame header and rejects empty or oversized frames before any payload is read.
    static func payloadLength(header: Data) throws -> Int {
        guard header.count == headerLength else { throw TransportError.protocolViolation }
        let length = header.reduce(0) { $0 << 8 | Int($1) }
        guard (1...maximumFrameLength).contains(length) else { throw TransportError.protocolViolation }
        return length
    }

    /// Names reach a prompt on the other device: no control or line characters, no text direction
    /// overrides, no outer whitespace, at most 64 characters.
    static func sanitizedName(_ name: String, fallback: String = "iPhone") -> String {
        let kept = name.unicodeScalars.filter { !isRemoved($0) }
        var text = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > maximumNameLength {
            text = String(text.prefix(maximumNameLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? fallback : text
    }

    private static func isRemoved(_ scalar: Unicode.Scalar) -> Bool {
        // Control characters include every line break. Zero-width joiners stay: emoji need them.
        switch scalar.properties.generalCategory {
        case .control, .lineSeparator, .paragraphSeparator: return true
        default: break
        }
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }
}

/// Rejects JSON objects with keys the type does not define.
private enum StrictKeys {
    struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    static func validate<Keys: CodingKey & CaseIterable>(_ decoder: Decoder, allowed: Keys.Type) throws {
        let container = try decoder.container(keyedBy: AnyKey.self)
        let known = Set(Keys.allCases.map(\.stringValue))
        for key in container.allKeys where !known.contains(key.stringValue) {
            throw DecodingError.dataCorruptedError(forKey: key, in: container, debugDescription: "Unknown key")
        }
    }
}
