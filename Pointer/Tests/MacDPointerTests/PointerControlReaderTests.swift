import Foundation
import MacDPointer
import Testing

@Test func continuousTouchFramesRequireNegotiatedVersion() throws {
    let position = try #require(PointerPosition(x: 0.5, y: 0.25))
    let messages: [PointerControlMessage] = [.directTouch(.began, position), .directTouch(.moved, position),
                                             .directTouch(.ended, position), .directTouch(.cancelled, position)]
    var reader = PointerControlReader(format: .continuousTouch)
    var received: [PointerControlMessage] = []
    for message in messages {
        let bytes = try PointerControlPacket.encode(message, format: .continuousTouch)
        try reader.append(bytes.prefix(3)) { received.append($0) }
        try reader.append(bytes.dropFirst(3)) { received.append($0) }
        #expect(throws: PointerControlPacket.Failure.unsupportedMessage) {
            try PointerControlPacket.encode(message, format: .extended)
        }
        #expect(throws: PointerControlPacket.Failure.unsupportedVersion(3)) {
            try PointerControlPacket.decode(bytes, format: .extended)
        }
    }
    #expect(received == messages)
}

@Test func keyboardShortcutFramesRequireNegotiatedVersion() throws {
    let messages: [PointerControlMessage] = [
        .keyboard(.key(.tab)), .keyboard(.shortcut([.command], .character("c"))),
        .keyboard(.text("Mañana")), .keyboard(.shortcut([.option, .shift], .named(.left))),
        .keyboard(.key(.escape)), .keyboard(.key(.return)),
    ]
    var reader = PointerControlReader(format: .keyboardShortcuts)
    var received: [PointerControlMessage] = []
    for message in messages {
        let bytes = try PointerControlPacket.encode(message, format: .keyboardShortcuts)
        // Header and payload arrive in separate chunks, as they can on the wire.
        try reader.append(bytes.prefix(3)) { received.append($0) }
        try reader.append(bytes.dropFirst(3)) { received.append($0) }
        #expect(throws: PointerControlPacket.Failure.unsupportedVersion(4)) {
            try PointerControlPacket.decode(bytes, format: .continuousTouch)
        }
    }
    #expect(received == messages)
    try reader.finish()
}

@Test(arguments: [PointerControlFormat.extended, .continuousTouch])
func olderReadersCloseOnShortcutFramesAndLaterBytes(format: PointerControlFormat) throws {
    let version: UInt8 = format == .extended ? 2 : 3
    let valid = try PointerControlPacket.encode(.keyboard(.key(.return)), format: format)
    for invalid in [Data([version, 9, 0, 2, 1, 0x63]), Data([version, 4, 0, 1, 7])] {
        var reader = PointerControlReader(format: format)
        var received: [PointerControlMessage] = []
        #expect(throws: PointerControlPacket.Failure.invalidHeader) {
            try reader.append(valid + invalid + valid) { received.append($0) }
        }
        #expect(received == [.keyboard(.key(.return))])
        #expect(throws: PointerControlReader.Failure.closed) { try reader.finish() }
    }
}

@Suite
struct PointerControlReaderTests {
    @Test func reassemblesPacketsAndPreservesControlOrder() throws {
        let messages: [PointerControlMessage] = [
            .input(.click),
            .firstPresentation,
            .input(.move(dx: 4.5, dy: -2)),
            .input(.doubleClick),
        ]
        let packets = try messages.map(PointerControlPacket.encode)
        var reader = PointerControlReader()
        let session = UUID()
        var gate = PointerSessionGate()
        gate.beginAuthorizedSession(session)
        var seen: [TrackpadEvent] = []
        let receive = { (message: PointerControlMessage) in
            switch message {
            case .firstPresentation:
                gate.acknowledgeFirstPresentation(sessionID: session)
            case .input(let event):
                if gate.allowsInput(sessionID: session) { seen.append(event) }
            case .directClick, .directTouch, .keyboard:
                Issue.record("The legacy reader accepted an extended action")
            }
        }

        try reader.append(packets[0], onMessage: receive)
        #expect(seen.isEmpty)
        for byte in packets[1].dropLast() {
            try reader.append(Data([byte]), onMessage: receive)
        }
        #expect(!gate.allowsInput(sessionID: session))
        var combined = Data([0xAA, try #require(packets[1].last)])
        combined.append(packets[2])
        combined.append(packets[3])
        try reader.append(combined.dropFirst(), onMessage: receive)
        try reader.finish()

        #expect(seen == [.move(dx: 4.5, dy: -2), .doubleClick])
    }

    @Test func rejectsTruncatedMessagesAtEndOfStream() throws {
        let packet = try PointerControlPacket.encode(.input(.click))
        var reader = PointerControlReader()
        try reader.append(packet.dropLast()) { _ in Issue.record("A partial packet was delivered") }
        #expect(throws: PointerControlReader.Failure.incompleteMessage) { try reader.finish() }
        #expect(throws: PointerControlReader.Failure.closed) {
            try reader.append(packet) { _ in Issue.record("A closed reader delivered a message") }
        }
    }

    @Test func malformedPacketsCloseTheReaderWithoutDeliveringLaterMessages() throws {
        let packet = try PointerControlPacket.encode(.firstPresentation)
        var invalid = packet
        invalid[0] = 255
        invalid.append(packet)

        var reader = PointerControlReader()
        #expect(throws: PointerControlPacket.Failure.unsupportedVersion(255)) {
            try reader.append(invalid) { _ in Issue.record("A message followed an invalid packet") }
        }
        #expect(throws: PointerControlReader.Failure.closed) { try reader.finish() }
    }

    @Test func extendedReaderReassemblesFragmentedAndCombinedFramesInOrder() throws {
        let position = try #require(PointerPosition(x: 0.75, y: 0.5))
        let messages: [PointerControlMessage] = [
            .firstPresentation, .directClick(position), .keyboard(.text("Mañana ☕")), .keyboard(.key(.return)),
        ]
        let packets = try messages.map { try PointerControlPacket.encode($0, format: .extended) }
        var reader = PointerControlReader(format: .extended)
        var seen: [PointerControlMessage] = []
        for byte in (packets[0] + packets[1]).dropLast() {
            try reader.append(Data([byte])) { seen.append($0) }
        }
        #expect(seen == [.firstPresentation])
        try reader.append(packets[1].suffix(1) + packets[2] + packets[3]) { seen.append($0) }
        try reader.finish()
        #expect(seen == messages)
    }

    @Test func extendedReaderEnforcesLengthAtHeaderAndClosesOnTruncatedPayload() throws {
        let valid = try PointerControlPacket.encode(.keyboard(.text("Mañana")), format: .extended)
        var oversized = PointerControlReader(format: .extended)
        #expect(throws: PointerControlPacket.Failure.invalidSize) {
            try oversized.append(Data([2, 3, 0x04, 0x01]) + valid) { _ in
                Issue.record("An oversized header delivered a message")
            }
        }
        #expect(throws: PointerControlReader.Failure.closed) { try oversized.finish() }

        var truncated = PointerControlReader(format: .extended)
        try truncated.append(valid.dropLast()) { _ in Issue.record("A partial frame was delivered") }
        #expect(throws: PointerControlReader.Failure.incompleteMessage) { try truncated.finish() }
    }
}
