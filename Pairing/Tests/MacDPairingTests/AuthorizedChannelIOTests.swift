import Foundation
import Network
import Synchronization
import Testing
@testable import MacDPairing

/// Establishes mutual TLS on loopback and supplies channel metadata for both peers.
private struct ChannelPair {
    let client: AuthorizedChannel
    let server: AuthorizedChannel

    static func connect(onClientClose: @escaping @Sendable () -> Void = {}) async throws -> Self {
        let serverIdentity = try DeviceIdentity.ephemeral(commonName: "Authorized I/O Mac")
        let clientIdentity = try DeviceIdentity.ephemeral(commonName: "Authorized I/O iPhone")
        let parameters = PairingTLS.hostParameters(identity: serverIdentity)
        parameters.requiredInterfaceType = .loopback
        let listener = try NWListener(using: parameters, on: .any)
        let (incoming, continuation) = AsyncStream.makeStream(of: NWConnection.self)
        listener.newConnectionHandler = { continuation.yield($0) }
        defer {
            listener.cancel()
            continuation.finish()
        }

        let port = try await withTimeout(5) { try await startListener(listener) }
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
        async let connecting = openRawConnection(to: endpoint, expecting: serverIdentity.fingerprint, as: clientIdentity)
        let accepted = try await withTimeout(5) {
            var iterator = incoming.makeAsyncIterator()
            return try #require(await iterator.next())
        }
        let server = PairingConnection(accepted)
        do {
            try await server.start(timeout: 5)
            try #require(server.peerFingerprint() == clientIdentity.fingerprint)
            let serverQueue = try #require(server.connection.queue)
            let client = try await connecting
            do {
                try #require(client.peerFingerprint() == serverIdentity.fingerprint)
                let clientQueue = try #require(client.connection.queue)
                return Self(
                    client: AuthorizedChannel(
                        peer: pairedRecord(of: serverIdentity), kind: .video,
                        connection: client.connection, queue: clientQueue, onClose: onClientClose
                    ),
                    server: AuthorizedChannel(
                        peer: pairedRecord(of: clientIdentity, name: "iPhone"), kind: .video,
                        connection: server.connection, queue: serverQueue
                    )
                )
            } catch {
                client.cancel()
                throw error
            }
        } catch {
            server.cancel()
            throw error
        }
    }
}

@Suite("Authorized channel byte I/O", .serialized)
struct AuthorizedChannelIOTests {
    @Test("Reads bounded chunks in order and preserves the final bytes before EOF")
    func orderedChunksAndEOF() async throws {
        let pair = try await ChannelPair.connect()
        let client = AuthorizedChannelIO(pair.client)
        let server = AuthorizedChannelIO(pair.server)
        defer {
            client.close()
            server.close()
        }

        let first = Data((0..<1_500).map { UInt8(truncatingIfNeeded: $0) })
        let second = Data([0x34, 0x12, 0x34, 0x00])
        let final = Data([0x58, 0xf7])
        try await withTimeout(5) {
            async let sending: Void = {
                try await server.write(first, maximumOutstandingBytes: 0)
                try await server.write(second)
                try await server.write(final)
                pair.server.close()
            }()

            var received = Data()
            while let chunk = try await client.read(maximumLength: 17) {
                #expect((1...17).contains(chunk.count))
                received.append(chunk)
            }
            try await sending
            #expect(received == first + second + final)
            #expect(try await client.read() == nil)
        }
    }

    @Test("A pending read excludes another reader and allows writes until it is cancelled")
    func readAndWriteCanOverlap() async throws {
        let closeCount = Mutex(0)
        let pair = try await ChannelPair.connect(onClientClose: { closeCount.withLock { $0 += 1 } })
        let client = AuthorizedChannelIO(pair.client)
        let server = AuthorizedChannelIO(pair.server)
        defer {
            client.close()
            server.close()
        }

        try await withTimeout(5) {
            try await withThrowingTaskGroup(of: (any Error)?.self) { group in
                for _ in 0..<2 {
                    group.addTask { await failure { _ = try await client.read() } }
                }
                let duplicate = try await group.next() ?? nil
                #expect(duplicate as? AuthorizedChannelIO.UsageError == .readInProgress)

                let byte = Data([0xa3])
                try await client.write(byte)
                #expect(try await server.read() == byte)

                group.cancelAll()
                let cancelled = try await group.next() ?? nil
                #expect(cancelled is CancellationError)
            }
        }
        #expect(closeCount.withLock { $0 } == 1)
        client.close()
        #expect(closeCount.withLock { $0 } == 1)
    }

    @Test("A pending write excludes another writer and cancellation closes the channel")
    func overlappingWrites() async throws {
        let closeCount = Mutex(0)
        let pair = try await ChannelPair.connect(onClientClose: { closeCount.withLock { $0 += 1 } })
        let client = AuthorizedChannelIO(pair.client)
        let server = AuthorizedChannelIO(pair.server)
        // Hold the send completion until both write calls have reached the adapter.
        pair.client.queue.suspend()
        defer {
            pair.client.queue.resume()
            client.close()
            server.close()
        }

        try await withTimeout(5) {
            await withTaskGroup(of: (any Error)?.self) { group in
                for _ in 0..<2 {
                    group.addTask { await failure { try await client.write(Data([0x25])) } }
                }
                let duplicate = await group.next() ?? nil
                #expect(duplicate as? AuthorizedChannelIO.UsageError == .writeInProgress)

                group.cancelAll()
                let cancelled = await group.next() ?? nil
                #expect(cancelled is CancellationError)
            }
        }
        #expect(closeCount.withLock { $0 } == 1)
    }

    @Test("Invalid arguments are rejected and a write deadline closes the channel")
    func writeTimeout() async throws {
        let closeCount = Mutex(0)
        let pair = try await ChannelPair.connect(onClientClose: { closeCount.withLock { $0 += 1 } })
        let client = AuthorizedChannelIO(pair.client)
        let server = AuthorizedChannelIO(pair.server)
        defer {
            client.close()
            server.close()
        }

        await #expect(throws: AuthorizedChannelIO.UsageError.invalidMaximumLength) {
            try await client.read(maximumLength: 0)
        }
        await #expect(throws: AuthorizedChannelIO.UsageError.invalidTimeout) {
            try await client.write(Data([0]), timeout: .infinity)
        }

        pair.client.queue.suspend()
        defer { pair.client.queue.resume() }
        let error = await failure { try await client.write(Data([0]), timeout: 0.05) }
        guard case .timedOut? = error as? TransportError else {
            Issue.record("Expected timeout, got \(String(describing: error))")
            return
        }
        #expect(closeCount.withLock { $0 } == 1)
    }

    @Test("A missing host status times out and closes the channel")
    func readTimeout() async throws {
        let closeCount = Mutex(0)
        let pair = try await ChannelPair.connect(onClientClose: { closeCount.withLock { $0 += 1 } })
        let client = AuthorizedChannelIO(pair.client)
        defer {
            client.close()
            pair.server.close()
        }

        let error = await failure { _ = try await SessionHostStatus.read(from: client, timeout: 0.05) }
        guard case .timedOut? = error as? TransportError else {
            Issue.record("Expected timeout, got \(String(describing: error))")
            return
        }
        #expect(closeCount.withLock { $0 } == 1)
    }
}
