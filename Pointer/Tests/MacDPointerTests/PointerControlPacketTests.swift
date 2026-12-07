import Foundation
import MacDPointer
import Testing

struct PointerControlPacketTests {
    @Test func matchesVersionOneBytesAndRoundTripsAllKinds() throws {
        let messages: [(PointerControlMessage, Data)] = [
            (.firstPresentation, Data([1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
            (.input(.move(dx: 1.5, dy: -2.25)), Data([
                1, 2, 0, 0, 0, 0, 0x01, 0x80, 0xff, 0xff, 0xfd, 0xc0,
            ])),
            (.input(.click), Data([1, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
            (.input(.doubleClick), Data([1, 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])),
        ]

        for (message, expected) in messages {
            let packet = try PointerControlPacket.encode(message)
            #expect(packet.count == PointerControlPacket.size)
            #expect(packet == expected)

            let storage = Data([0xaa, 0xbb, 0xcc]) + packet + Data([0xdd])
            let slice = storage[3..<(3 + packet.count)]
            #expect(slice.startIndex == 3)
            #expect(try PointerControlPacket.decode(slice) == message)
        }
    }

    @Test func roundsMotionAndAcceptsTheInclusiveLimit() throws {
        let fractional = try PointerControlPacket.encode(.input(.move(dx: 1 / 512, dy: -1 / 512)))
        #expect(try PointerControlPacket.decode(fractional) == .input(.move(dx: 1 / 256, dy: -1 / 256)))

        let limit = PointerControlPacket.maximumDelta
        let extreme = PointerControlMessage.input(.move(dx: -limit, dy: limit))
        let packet = try PointerControlPacket.encode(extreme)
        #expect(try PointerControlPacket.decode(packet) == extreme)
    }

    @Test func rejectsNonfiniteAndOutOfRangeMotion() throws {
        let limit = PointerControlPacket.maximumDelta
        for value in [Double.nan, Double.infinity, -Double.infinity, limit.nextUp, -limit.nextUp] {
            #expect(throws: PointerControlPacket.Failure.invalidDelta) {
                _ = try PointerControlPacket.encode(.input(.move(dx: value, dy: 0)))
            }
            #expect(throws: PointerControlPacket.Failure.invalidDelta) {
                _ = try PointerControlPacket.encode(.input(.move(dx: 0, dy: value)))
            }
        }

        for invalid in [
            Data([1, 2, 0, 0, 0, 0x10, 0, 1, 0, 0, 0, 0]),
            Data([1, 2, 0, 0, 0, 0, 0, 0, 0xff, 0xef, 0xff, 0xff]),
            Data([1, 2, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0]),
        ] {
            #expect(throws: PointerControlPacket.Failure.invalidDelta) {
                _ = try PointerControlPacket.decode(invalid)
            }
        }
    }

    @Test func rejectsInvalidLengthAndVersion() throws {
        let packet = try PointerControlPacket.encode(.firstPresentation)
        for invalid in [Data(), packet.dropLast(), packet + Data([0])] {
            #expect(throws: PointerControlPacket.Failure.invalidSize) {
                _ = try PointerControlPacket.decode(invalid)
            }
        }

        var unsupported = packet
        unsupported[0] = 2
        #expect(throws: PointerControlPacket.Failure.unsupportedVersion(2)) {
            _ = try PointerControlPacket.decode(unsupported)
        }
    }

    @Test func rejectsUnknownKindsAndNonzeroUnusedFields() throws {
        let packet = try PointerControlPacket.encode(.firstPresentation)
        for (offset, value): (Int, UInt8) in [(1, 0), (1, 0x81), (2, 1), (3, 1)] {
            var invalid = packet
            invalid[offset] = value
            #expect(throws: PointerControlPacket.Failure.invalidHeader) {
                _ = try PointerControlPacket.decode(invalid)
            }
        }

        for message in [PointerControlMessage.firstPresentation, .input(.click), .input(.doubleClick)] {
            let packet = try PointerControlPacket.encode(message)
            for offset in [7, 11] {
                var invalid = packet
                invalid[offset] = 1
                #expect(throws: PointerControlPacket.Failure.invalidHeader) {
                    _ = try PointerControlPacket.decode(invalid)
                }
            }
        }
    }

    @Test func extendedFramesRoundTripCoordinatesAndComposedText() throws {
        let position = try #require(PointerPosition(x: 0.25, y: 1))
        let messages: [PointerControlMessage] = [
            .firstPresentation,
            .input(.move(dx: 1.5, dy: -2.25)),
            .input(.doubleClick),
            .directClick(position),
            .keyboard(.text("\u{FEFF}Mañana, café ☕ 👨‍👩‍👧‍👦")),
            .keyboard(.text(String(repeating: "x", count: RemoteKeyboardEvent.maximumTextUTF8Bytes))),
        ] + RemoteKey.allCases.map { .keyboard(.key($0)) }

        for message in messages {
            let frame = try PointerControlPacket.encode(message, format: .extended)
            let storage = Data([0xaa]) + frame + Data([0xbb])
            let decoded = try PointerControlPacket.decode(storage[1...frame.count], format: .extended)
            #expect(decoded == message)
            if case .keyboard(.text(let actual)) = decoded, case .keyboard(.text(let original)) = message {
                #expect(Data(actual.utf8) == Data(original.utf8))
            }
        }

        #expect(throws: PointerControlPacket.Failure.unsupportedMessage) {
            _ = try PointerControlPacket.encode(.directClick(position))
        }
    }

    @Test func extendedFramesRejectInvalidCoordinatesKeysAndText() throws {
        var invalidPosition = Data([2, 2, 0, 16])
        withUnsafeBytes(of: Double.nan.bitPattern.bigEndian) { invalidPosition.append(contentsOf: $0) }
        invalidPosition.append(Data(repeating: 0, count: 8))
        #expect(throws: PointerControlPacket.Failure.invalidPosition) {
            _ = try PointerControlPacket.decode(invalidPosition, format: .extended)
        }
        #expect(throws: PointerControlPacket.Failure.invalidHeader) {
            _ = try PointerControlPacket.decode(Data([2, 4, 0, 1, 255]), format: .extended)
        }
        #expect(throws: PointerControlPacket.Failure.invalidText) {
            _ = try PointerControlPacket.decode(Data([2, 3, 0, 1, 255]), format: .extended)
        }

        for text in ["", "un salto\nde línea", String(repeating: "é", count: 513)] {
            #expect(throws: PointerControlPacket.Failure.invalidText) {
                _ = try PointerControlPacket.encode(.keyboard(.text(text)), format: .extended)
            }
        }
    }
}
