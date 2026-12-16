import AppKit
import CoreGraphics
import Foundation
import MacDPairing
import MacDPointer
import MacDVideo
import Network
import Observation

/// Owns the pairing host, its live session, and the state shown by both Mac windows.
@MainActor
@Observable
final class PairingController {
    enum Access: Hashable {
        case bonjour
        case direct
    }

    /// What the pairing window shows. The invitation lives only while that window is open.
    enum Phase: Equatable {
        /// No invitation: the window is closed or the Mac is hidden.
        case idle
        case preparing
        case code(PairingInvitation)
        case codeEnded(CodeEnd)
        /// A valid request waits for the person. `isAnswered` once Aprobar or Rechazar was clicked.
        case request(PairingRequest, isAnswered: Bool)
        /// The last request, and how it ended.
        case finished(PairingOutcome)

        var pendingRequest: PairingRequest? {
            if case .request(let request, _) = self { request } else { nil }
        }
    }

    /// Why the code on screen stopped working.
    enum CodeEnd: Equatable {
        case expired
        /// An attempt consumed it. A code serves one attempt, even a wrong one.
        case used
    }

    private(set) var phase = Phase.idle
    /// Every iPhone this Mac trusts, in display order.
    private(set) var pairedDevices: [PairedDevice] = []
    /// Why the identity could not be prepared, until a later attempt succeeds.
    private(set) var identityError: (any Error)?
    private(set) var videoState = VideoSessionState()
    private(set) var canCaptureScreen = false
    private(set) var canPublishEvents = false
    var connectedDeviceName: String? { currentSession?.channels.peer.name }

    /// Live sessions stay opt-in for hardware testing until console-lock behavior is verified.
    /// A local Debug preference also applies to launches from the Dock and permission dialogs.
    let liveSessionsEnabled: Bool = {
        #if DEBUG
        CommandLine.arguments.contains("--enable-live-session-for-testing")
            || UserDefaults.standard.bool(forKey: "EnableLiveSessionForTesting")
        #else
        false
        #endif
    }()

    @ObservationIgnored private let storage = Storage.current
    @ObservationIgnored private var host: PairingHost?
    @ObservationIgnored private var preparation: Task<Void, Never>?
    @ObservationIgnored private var reload: Task<Void, Never>?
    /// The last command sent to the host. Commands run one at a time, in the order they were
    /// issued, so a close can never overtake the open that followed it, or the reverse.
    @ObservationIgnored private var commands: Task<Void, Never>?
    /// Changes with every open and close, so the answer to an older open is ignored.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let binding = SessionChannelBinding()
    @ObservationIgnored private let pointer = MacPointerController()
    @ObservationIgnored private var pendingSession: PendingSession?
    private var currentSession: LiveSession?
    @ObservationIgnored private var deniedSession: LiveSession?
    @ObservationIgnored private var denialNotice: Task<Void, Never>?
    @ObservationIgnored private var bindingRelease: Task<Void, Never>?
    @ObservationIgnored private var captureStop: Task<Void, Never>?
    @ObservationIgnored private var revocationsInProgress = Set<IdentityFingerprint>()
    @ObservationIgnored private var acceptingAccess: Set<Access> = []
    @ObservationIgnored private var connectionSources: [ObjectIdentifier: ConnectionSource] = [:]
    @ObservationIgnored private var sessionGeneration = 0
    @ObservationIgnored private var consoleActive = true
    @ObservationIgnored private var systemAwake = true
    @ObservationIgnored private var screensAwake = true
    @ObservationIgnored private let workspaceObservers = WorkspaceObservers()
    #if DEBUG
    @ObservationIgnored private var printsTestCode = CommandLine.arguments.contains("--open-pairing-for-testing")
    #endif

    init() {
        observeWorkspace()
    }

    // MARK: Host

    /// Returns the host once its identity is ready, or nil when it could not be prepared.
    /// The identity loads off the main actor, because the login keychain may show a prompt.
    /// `displayName` is only the first name: `setDisplayName` follows what Bonjour registers.
    func prepareHost(displayName: String) async -> PairingHost? {
        if let host { return host }
        if preparation == nil {
            let makeIdentity = storage.makeIdentity
            preparation = Task { [self] in
                defer { preparation = nil }
                do {
                    let identity = try await Task.detached(priority: .userInitiated) { try makeIdentity() }.value
                    let host = PairingHost(identity: identity, displayName: displayName, store: storage.devices)
                    self.host = host
                    identityError = nil
                    listen(to: host)
                    consumeChannels(of: host)
                } catch {
                    identityError = error
                }
            }
        }
        await preparation?.value
        return host
    }

    /// The name iPhones receive is the one the Mac advertises, which Bonjour may have adjusted.
    func setDisplayName(_ name: String) {
        send { await $0.setDisplayName(name) }
    }

    // MARK: Invitation

    /// Replaces the code on screen, and any request still waiting, with a fresh invitation.
    func openInvitation() {
        guard host != nil else { return }
        generation += 1
        let current = generation
        phase = .preparing
        send { [self] host in
            let invitation = await host.openInvitation()
            guard generation == current else { return }
            if case .preparing = phase { phase = .code(invitation) }
            #if DEBUG
            printTestCode(of: invitation)
            #endif
        }
    }

    /// Invalidates the code and rejects a request that is still waiting.
    func closeInvitation() {
        generation += 1
        phase = .idle
        send { await $0.closeInvitation() }
    }

    func approve() {
        answer(approving: true)
    }

    func reject() {
        answer(approving: false)
    }

    private func answer(approving: Bool) {
        guard case .request(let request, isAnswered: false) = phase else { return }
        phase = .request(request, isAnswered: true)
        send { host in
            if approving {
                await host.approve(request.id)
            } else {
                await host.reject(request.id)
            }
        }
    }

    private func send(_ command: @escaping @MainActor (PairingHost) async -> Void) {
        guard let host else { return }
        let previous = commands
        commands = Task {
            await previous?.value
            await command(host)
        }
    }

    // MARK: Events

    /// Consumes the host events for as long as the controller lives.
    private func listen(to host: PairingHost) {
        Task { [weak self] in
            for await event in host.events {
                self?.apply(event)
            }
        }
    }

    private func apply(_ event: PairingHostEvent) {
        switch event {
        case .invitationChanged(let invitation?):
            switch phase {
            case .preparing, .code, .codeEnded: phase = .code(invitation)
            default: break
            }
        case .invitationChanged(nil):
            // A code that ends at its deadline expired. Any earlier end is an attempt using it.
            if case .code(let current) = phase {
                phase = .codeEnded(current.expiresAt.timeIntervalSinceNow < 1 ? .expired : .used)
            }
        case .requestReceived(let request):
            switch phase {
            case .code, .codeEnded, .request: phase = .request(request, isAnswered: false)
            default: break
            }
        case .requestFinished(let id, let outcome):
            if case .approved = outcome { reloadPairedDevices() }
            if case .request(let request, _) = phase, request.id == id { phase = .finished(outcome) }
        case .deviceRevoked(let fingerprint):
            endSessions(of: fingerprint)
            reloadPairedDevices()
        case .attemptRejected, .deviceVerified:
            // Attempts that name another code do not touch the one on screen, so only the
            // invitation events say when it stops working.
            break
        }
    }

    // MARK: Channels

    /// Keeps each connection tied to the listener and console state that admitted it.
    func handle(_ connection: NWConnection, with host: PairingHost, via access: Access) {
        guard acceptingAccess.contains(access) else {
            connection.forceCancel()
            return
        }
        connectionSources = connectionSources.filter { $0.value.connection != nil }
        connectionSources[ObjectIdentifier(connection)] = ConnectionSource(
            connection: connection, access: access, sessionGeneration: consoleIsAvailable ? sessionGeneration : nil
        )
        host.handle(connection)
    }

    func setAccepting(_ accepting: Bool, via access: Access) {
        if accepting {
            acceptingAccess.insert(access)
            return
        }
        guard acceptingAccess.remove(access) != nil else { return }

        let disabled = connectionSources.filter { $0.value.access == access }
        for (id, source) in disabled {
            connectionSources.removeValue(forKey: id)
            source.connection?.forceCancel()
        }
        func usedDisabledAccess(_ channel: AuthorizedChannel?) -> Bool {
            guard let channel else { return false }
            return disabled[ObjectIdentifier(channel.connection)]?.connection === channel.connection
        }

        if let pendingSession, usedDisabledAccess(pendingSession.control) || usedDisabledAccess(pendingSession.video) {
            closePendingSession()
        }
        if let session = currentSession {
            if session.accesses.contains(access) {
                endSession(session.channels.id, interrupted: true, reason: .hostUnavailable)
            } else if let audio = session.audioChannel, usedDisabledAccess(audio) {
                stopAudio(in: session, channel: audio)
            }
        }
        if deniedSession?.accesses.contains(access) == true {
            closeDenialNotice()
        }
        // The invitation is shared by both listeners. Close it before any pending request can be approved.
        closeInvitation()
    }

    private func consumeChannels(of host: PairingHost) {
        let channels = host.channels
        Task { [weak self] in
            for await channel in channels {
                guard let self else {
                    channel.close()
                    continue
                }
                self.route(channel)
            }
            self?.suspendSessions(reason: .hostUnavailable)
        }
    }

    private func route(_ channel: AuthorizedChannel) {
        let source = connectionSources[ObjectIdentifier(channel.connection)]
        guard let source, source.connection === channel.connection, acceptingAccess.contains(source.access),
              source.sessionGeneration == sessionGeneration, consoleIsAvailable,
              !revocationsInProgress.contains(channel.peer.fingerprint), deniedSession == nil else {
            channel.close()
            return
        }
        if channel.kind == .systemAudio {
            acceptAudio(on: channel)
            return
        }
        guard currentSession == nil else { channel.close(); return }
        switch channel.kind {
        case .control, .controlV2, .controlV3, .controlV4: offerSession(on: channel, via: source.access)
        case .video: acceptVideo(on: channel, via: source.access)
        default: channel.close()
        }
    }

    private func offerSession(on channel: AuthorizedChannel, via access: Access) {
        closePendingSession()
        let pending = PendingSession(control: channel, access: access)
        pendingSession = pending
        let previousRelease = bindingRelease
        pending.offer = Task { [weak self, weak pending, binding] in
            await previousRelease?.value
            guard let self, let pending, self.pendingSession === pending, !Task.isCancelled else { return false }
            do {
                try await binding.offer(control: channel)
                return self.pendingSession === pending
            } catch {
                if self.pendingSession === pending { self.closePendingSession() }
                return false
            }
        }
    }

    private func acceptVideo(on channel: AuthorizedChannel, via access: Access) {
        guard let pending = pendingSession, pending.video == nil,
              pending.control.peer.fingerprint == channel.peer.fingerprint else {
            channel.close()
            return
        }
        pending.video = channel
        pending.acceptance = Task { [weak self, weak pending, binding] in
            guard let offer = pending?.offer, await offer.value, let self, let pending,
                  self.pendingSession === pending, !Task.isCancelled else {
                channel.close()
                return
            }
            do {
                let channels = try await binding.accept(video: channel)
                guard self.pendingSession === pending else {
                    channels.close()
                    await binding.close(sessionID: channels.id)
                    return
                }
                guard self.consoleIsAvailable else {
                    self.suspendSessions(reason: .screenLocked)
                    return
                }
                self.pendingSession = nil
                self.startSession(channels, accesses: [pending.access, access])
            } catch {
                if self.pendingSession === pending {
                    pending.video = nil
                    pending.acceptance = nil
                }
            }
        }
    }

    private func closePendingSession() {
        guard let pending = pendingSession else { return }
        pendingSession = nil
        pending.control.close()
        pending.video?.close()
        pending.offer?.cancel()
        pending.acceptance?.cancel()
        releaseBinding(pending.control.id)
    }

    // MARK: Live session

    private func startSession(_ channels: BoundSessionChannels, accesses: Set<Access>) {
        let session = LiveSession(channels: channels, accesses: accesses)
        currentSession = session
        session.diagnostics?.record(.sessionStarted)
        videoState.begin(channels.id)
        session.statusMonitor = Task { [weak self, weak session] in
            guard let self, let session else { return }
            await self.monitorSession(session)
        }
    }

    private func monitorSession(_ session: LiveSession) async {
        let id = session.channels.id
        guard isCurrent(id), checkConsole() else { return }
        guard liveSessionsEnabled else {
            decline(session, with: .screenSharingUnavailable)
            return
        }
        refreshPermissions()
        guard isCurrent(id) else { return }

        do {
            var status = pointerStatus
            try await status.send(on: session.channels.control, timeout: 2)
            guard isCurrent(id), checkConsole() else { return }
            startSessionIO(session)

            while !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(500))
                guard isCurrent(id), checkConsole() else { return }
                refreshPermissions()
                guard isCurrent(id), !session.sendingVideo || checkCapturedDisplay(for: session) else { return }
                let currentStatus = pointerStatus
                if status != currentStatus {
                    try await currentStatus.send(on: session.channels.control, timeout: 2)
                    status = currentStatus
                }
            }
        } catch {
            endSession(id, interrupted: true, reason: .controlWriteFailed)
        }
    }

    private func startSessionIO(_ session: LiveSession) {
        let channels = session.channels
        let id = channels.id
        session.controlReader = Task { [weak self] in
            await self?.readControl(from: channels)
        }
        // The iPhone sends no video bytes after binding. Read once to detect even an idle
        // video stream's EOF, failure, or unexpected data without waiting for another frame.
        session.videoMonitor = Task { [weak self] in
            do {
                let bytes = try await channels.video.read(maximumLength: 1)
                self?.endSession(id, interrupted: true, reason: bytes == nil ? .videoEOF : .videoReadFailed)
            } catch {
                self?.endSession(id, interrupted: true, reason: .videoReadFailed)
            }
        }
        let previousCaptureStop = captureStop
        session.captureStart = Task { [weak self, capture = session.capture, diagnostics = session.diagnostics] in
            await previousCaptureStop?.value
            guard let self, self.isCurrent(id), self.checkConsole(), !Task.isCancelled else { return }
            do {
                try await capture.start(
                    diagnostics: diagnostics,
                    writeFrame: { [weak self] bytes in
                        guard let self else { throw CancellationError() }
                        try await self.writeFrame(bytes, sessionID: id)
                    },
                    onFailure: { [weak self] error in
                        Task { @MainActor [weak self] in self?.captureFailed(id, error: error) }
                    }
                )
            } catch {
                self.captureFailed(id, error: error)
            }
        }
    }

    private func acceptAudio(on channel: AuthorizedChannel) {
        guard let session = currentSession, session.audioChannel == nil, session.sendingVideo,
              session.channels.peer.fingerprint == channel.peer.fingerprint,
              checkScreenRecording(for: session), let display = session.capture.activeDisplay else {
            channel.close()
            return
        }
        session.audioChannel = channel
        session.diagnostics?.record(.audioRequested)
        session.audioTask = Task { [weak self, weak session] in
            guard let self, let session else { channel.close(); return }
            defer { self.stopAudio(in: session, channel: channel) }
            do {
                let io = try await session.channels.bindAudio(channel, as: .host)
                guard session.audioChannel === channel, self.isCurrent(session.channels.id) else {
                    session.channels.closeAudio(io)
                    return
                }
                guard self.checkConsole(), self.checkScreenRecording(for: session) else { return }
                session.diagnostics?.record(.audioBound)
                // A muted iPhone closes audio. Watch for its EOF even when the Mac is silent.
                session.audioMonitor = Task {
                    _ = try? await io.read(maximumLength: 1)
                    self.stopAudio(in: session, channel: channel)
                }
                try await SystemAudioCapture.run(displayID: display.id, diagnostics: session.diagnostics) { [weak self, weak session] packet in
                    guard let self, let session, await self.maySendAudio(in: session, on: channel) else {
                        throw CancellationError()
                    }
                    // The write returns once TCP holds under ~100 ms of audio unacknowledged. While it waits,
                    // capture keeps only the newest audio, so a slow network drops sound instead of delaying it.
                    // The wait counts toward the timeout, which therefore outlasts a brief Wi-Fi stall.
                    try await io.write(packet, timeout: 5, maximumOutstandingBytes: SystemAudioCapture.maximumOutstandingBytes)
                }
            } catch {
                if !Task.isCancelled { session.diagnostics?.record(.audioFailed) }
            }
        }
    }

    private func maySendAudio(in session: LiveSession, on channel: AuthorizedChannel) -> Bool {
        currentSession === session && session.audioChannel === channel
            && checkConsole() && checkScreenRecording(for: session)
    }

    private func stopAudio(in session: LiveSession, channel: AuthorizedChannel) {
        guard session.audioChannel === channel else { return }
        session.audioChannel = nil
        session.audioTask?.cancel()
        session.channels.closeAudio()
        channel.close()
        session.audioTask = nil
        session.audioMonitor?.cancel()
        session.audioMonitor = nil
    }

    private func readControl(from channels: BoundSessionChannels) async {
        let id = channels.id
        let format = Self.controlFormat(for: channels.controlKind)
        var reader = PointerControlReader(format: format)
        var reason = VideoSessionDiagnostics.EndReason.controlReadFailed
        defer { endSession(id, interrupted: true, reason: reason) }
        do {
            // Bound the synchronous input work between console and permission checks.
            while let bytes = try await channels.control.read(maximumLength: PointerControlPacket.size * 16) {
                guard let session = currentSession, session.channels.id == id,
                      checkConsole(), checkScreenRecording(for: session) else { return }
                reason = .invalidControl
                try reader.append(bytes) { message in
                    guard isCurrent(id), session.sendingVideo, checkCapturedDisplay(for: session) else { return }
                    if pointer.receive(message, sessionID: id), case .firstPresentation = message {
                        videoState.confirmFirstPresentation(id)
                        session.diagnostics?.record(.firstFrameAcknowledged)
                    }
                }
                reason = .controlReadFailed
            }
            reason = .invalidControl
            try reader.finish()
            reason = .controlEOF
        } catch {
            // An invalid control packet or any read failure ends the session.
        }
    }

    private func writeFrame(_ bytes: Data, sessionID: UUID) async throws {
        guard let session = currentSession, session.channels.id == sessionID,
              checkConsole(), checkScreenRecording(for: session),
              checkCapturedDisplay(for: session) else { throw CancellationError() }
        if !session.sendingVideo {
            let format = Self.controlFormat(for: session.channels.controlKind)
            pointer.beginAuthorizedSession(sessionID, format: format)
            session.sendingVideo = true
        }
        do {
            // At the 3 Mbit/s encoder target, 48 KiB is about 130 ms of outstanding video.
            try await session.channels.video.write(bytes, maximumOutstandingBytes: 48 * 1024)
        } catch {
            if isCurrent(sessionID) { session.diagnostics?.end(.videoWriteFailed) }
            throw error
        }
    }

    private func checkCapturedDisplay(for session: LiveSession) -> Bool {
        guard let display = session.capture.activeDisplay,
              display.id == CGMainDisplayID(), display.bounds == CGDisplayBounds(display.id) else {
            endSession(session.channels.id, interrupted: true, reason: .displayChanged)
            return false
        }
        return true
    }

    private static func controlFormat(for kind: ChannelKind) -> PointerControlFormat {
        switch kind {
        case .controlV4: .keyboardShortcuts
        case .controlV3: .continuousTouch
        case .controlV2: .extended
        default: .legacy
        }
    }

    private func captureFailed(_ id: UUID, error: any Error) {
        guard let session = currentSession, session.channels.id == id else { return }
        if case .screenRecordingPermissionDenied? = error as? PrimaryDisplayCapture.CaptureError {
            canCaptureScreen = false
            decline(session, with: .screenRecordingPermissionRequired)
        } else if checkScreenRecording(for: session) {
            endSession(id, interrupted: true, reason: .captureFailed)
        }
    }

    func disconnectSession(_ id: UUID) {
        endSession(id, interrupted: false, reason: .userDisconnected)
    }

    private func isCurrent(_ id: UUID) -> Bool {
        currentSession?.channels.id == id
    }

    private func retireSession(_ id: UUID, interrupted: Bool) -> LiveSession? {
        guard let session = currentSession, session.channels.id == id else { return nil }
        if let audio = session.audioChannel { stopAudio(in: session, channel: audio) }
        pointer.endSession(id)
        currentSession = nil
        videoState.end(id, interrupted: interrupted)
        return session
    }

    private func endSession(_ id: UUID, interrupted: Bool, reason: VideoSessionDiagnostics.EndReason) {
        guard let session = retireSession(id, interrupted: interrupted) else { return }
        session.diagnostics?.end(reason)
        closeSessionChannels(session)
        stopCapture(of: session)
    }

    private func closeSessionChannels(_ session: LiveSession) {
        session.channels.close()
        session.statusMonitor?.cancel()
        session.controlReader?.cancel()
        session.videoMonitor?.cancel()
        releaseBinding(session.channels.id)
    }

    private func stopCapture(of session: LiveSession) {
        guard let start = session.captureStart else { return }
        start.cancel()
        let previous = captureStop
        captureStop = Task { [capture = session.capture] in
            await capture.stop()
            await previous?.value
        }
    }

    private func releaseBinding(_ id: UUID) {
        let previous = bindingRelease
        bindingRelease = Task { [binding] in
            await previous?.value
            await binding.close(sessionID: id)
        }
    }

    // MARK: Permissions and availability

    func refreshPermissions() {
        // macOS caches the screen recording answer for the life of the process: a grant made
        // while Mac D is open only shows up after a relaunch. Accessibility is read live.
        canCaptureScreen = CGPreflightScreenCaptureAccess()
        canPublishEvents = CGPreflightPostEventAccess() || AXIsProcessTrusted()
        if !canPublishEvents, let session = currentSession {
            pointer.cancelDirectTouch(sessionID: session.channels.id)
        }
        if let session = currentSession, liveSessionsEnabled, !canCaptureScreen {
            decline(session, with: .screenRecordingPermissionRequired)
        }
    }

    private var pointerStatus: SessionHostStatus {
        canPublishEvents ? .controlAvailable : .accessibilityPermissionRequired
    }

    private func checkScreenRecording(for session: LiveSession) -> Bool {
        guard CGPreflightScreenCaptureAccess() else {
            canCaptureScreen = false
            decline(session, with: .screenRecordingPermissionRequired)
            return false
        }
        return true
    }

    private func decline(_ session: LiveSession, with status: SessionHostStatus) {
        guard retireSession(session.channels.id, interrupted: true) != nil else { return }
        session.diagnostics?.end(status == .screenRecordingPermissionRequired ? .permissionLost : .hostUnavailable)
        deniedSession = session
        let wasReading = session.controlReader != nil
        if wasReading { session.channels.video.close() }
        stopCapture(of: session)

        // Keep control open briefly to deliver the reason. The normal status writer can
        // finish a pending write, and teardown can still abort this notice at any time.
        denialNotice = Task { [weak self, weak session] in
            guard let session else { return }
            await session.statusMonitor?.value
            guard let self, self.deniedSession === session, !Task.isCancelled else { return }
            defer { self.closeDenialNotice() }
            do {
                try await status.send(on: session.channels.control, timeout: 2)
                if !wasReading {
                    _ = try await session.channels.control.read(maximumLength: 1, timeout: 2)
                }
            } catch {
                // The status is best effort when the iPhone has already gone away.
            }
        }
    }

    private func closeDenialNotice() {
        guard let session = deniedSession else { return }
        deniedSession = nil
        denialNotice?.cancel()
        denialNotice = nil
        closeSessionChannels(session)
    }

    private var consoleIsAvailable: Bool {
        guard consoleActive, systemAwake, screensAwake else { return false }
        // A build that only sends an unavailable status does not need an active display.
        guard liveSessionsEnabled else { return true }
        let display = CGMainDisplayID()
        guard display != 0, CGDisplayIsAsleep(display) == 0,
              let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        // These keys are defined by the public CoreGraphics CGSession.h header.
        return (session["kCGSSessionOnConsoleKey"] as? Bool) == true
            && (session["kCGSessionLoginDoneKey"] as? Bool) == true
    }

    private func checkConsole() -> Bool {
        guard consoleIsAvailable else {
            suspendSessions(reason: .screenLocked)
            return false
        }
        return true
    }

    private func observeWorkspace() {
        workspaceObservers.on(NSWorkspace.sessionDidResignActiveNotification) { [weak self] in
            self?.consoleActive = false
            self?.suspendSessions(reason: .screenLocked)
        }
        workspaceObservers.on(NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in
            self?.consoleActive = true
        }
        workspaceObservers.on(NSWorkspace.willSleepNotification) { [weak self] in
            self?.systemAwake = false
            self?.suspendSessions(reason: .screenLocked)
        }
        workspaceObservers.on(NSWorkspace.didWakeNotification) { [weak self] in
            self?.systemAwake = true
        }
        workspaceObservers.on(NSWorkspace.screensDidSleepNotification) { [weak self] in
            self?.screensAwake = false
            self?.suspendSessions(reason: .screenLocked)
        }
        workspaceObservers.on(NSWorkspace.screensDidWakeNotification) { [weak self] in
            self?.screensAwake = true
        }
    }

    private func suspendSessions(reason: VideoSessionDiagnostics.EndReason) {
        sessionGeneration += 1
        if let id = currentSession?.channels.id { endSession(id, interrupted: true, reason: reason) }
        closePendingSession()
        closeDenialNotice()
    }

    private func endSessions(of fingerprint: IdentityFingerprint) {
        if let channels = currentSession?.channels, channels.peer.fingerprint == fingerprint {
            endSession(channels.id, interrupted: true, reason: .revoked)
        }
        if pendingSession?.control.peer.fingerprint == fingerprint { closePendingSession() }
        if deniedSession?.channels.peer.fingerprint == fingerprint { closeDenialNotice() }
    }

    // MARK: Paired devices

    /// Reads the trusted iPhones when the menu panel opens, not at launch: on the login keychain a
    /// development build may need the person's consent. Keychain reads never run on the main actor.
    func reloadPairedDevices() {
        reload?.cancel()
        let store = storage.devices
        reload = Task { [self] in
            let devices = try? await Task.detached { try store.devices() }.value
            guard !Task.isCancelled, let devices else { return }
            pairedDevices = devices
        }
    }

    /// Revokes an iPhone: its record goes and its open channels close. Returns false when that failed.
    /// The list reloads either way.
    func revoke(_ device: PairedDevice) async -> Bool {
        let fingerprint = device.fingerprint
        guard revocationsInProgress.insert(fingerprint).inserted else { return false }
        defer { revocationsInProgress.remove(fingerprint) }
        endSessions(of: fingerprint)

        let revoked: Bool
        if let host {
            do {
                try await host.revoke(fingerprint)
                revoked = true
            } catch {
                revoked = false
            }
        } else {
            // Without a host nothing is connected, so the stored record is all that needs to go.
            let store = storage.devices
            revoked = await Task.detached(priority: .userInitiated) { () -> Bool in
                do {
                    try store.remove(fingerprint)
                    return true
                } catch {
                    return false
                }
            }.value
        }
        reloadPairedDevices()
        return revoked
    }

    #if DEBUG
    /// Test hook: prints the first code to stdout so a script can hand it to the iPhone simulator.
    private func printTestCode(of invitation: PairingInvitation) {
        guard printsTestCode else { return }
        printsTestCode = false
        try? FileHandle.standardOutput.write(contentsOf: Data("MACD_TEST_PAIRING_CODE=\(invitation.code.stringValue)\n".utf8))
    }
    #endif
}

private struct ConnectionSource {
    weak var connection: NWConnection?
    let access: PairingController.Access
    let sessionGeneration: Int?
}

@MainActor
private final class PendingSession {
    let control: AuthorizedChannel
    let access: PairingController.Access
    var offer: Task<Bool, Never>?
    var video: AuthorizedChannel?
    var acceptance: Task<Void, Never>?

    init(control: AuthorizedChannel, access: PairingController.Access) {
        self.control = control
        self.access = access
    }
}

@MainActor
private final class LiveSession {
    let channels: BoundSessionChannels
    let accesses: Set<PairingController.Access>
    let diagnostics: VideoSessionDiagnostics?
    let capture = PrimaryDisplayCapture()
    var sendingVideo = false
    var statusMonitor: Task<Void, Never>?
    var controlReader: Task<Void, Never>?
    var videoMonitor: Task<Void, Never>?
    var captureStart: Task<Void, Never>?
    var audioChannel: AuthorizedChannel?
    var audioTask: Task<Void, Never>?
    var audioMonitor: Task<Void, Never>?

    init(channels: BoundSessionChannels, accesses: Set<PairingController.Access>) {
        self.channels = channels
        self.accesses = accesses
        diagnostics = VideoSessionDiagnostics.configured(sessionID: channels.diagnosticsID, side: .host)
    }
}

@MainActor
private final class WorkspaceObservers {
    private final class Subscription {
        let center: NotificationCenter
        let token: any NSObjectProtocol

        init(center: NotificationCenter, token: any NSObjectProtocol) {
            self.center = center
            self.token = token
        }

        deinit { center.removeObserver(token) }
    }

    private var subscriptions: [Subscription] = []

    func on(_ name: Notification.Name, perform action: @escaping @MainActor @Sendable () -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
        subscriptions.append(Subscription(center: center, token: token))
    }
}

/// Where the Mac keeps its identity and the iPhones it trusts.
private struct Storage: Sendable {
    let devices: any PairedDeviceStore
    let makeIdentity: @Sendable () throws -> DeviceIdentity

    /// The login keychain. DEBUG runs that advertise for testing use memory only.
    static var current: Storage {
        #if DEBUG
        if CommandLine.arguments.contains("--advertise-for-testing") {
            return Storage(devices: InMemoryPairedDeviceStore(), makeIdentity: { try DeviceIdentity.ephemeral() })
        }
        #endif
        let configuration = KeychainConfiguration.app(service: "com.macd.host")
        return Storage(
            devices: KeychainPairedDeviceStore(configuration: configuration),
            makeIdentity: { try KeychainIdentityStore(configuration: configuration).loadOrCreate(commonName: "Mac D") }
        )
    }
}
