import Dispatch
import MacDPairing
import MacDPointer
import MacDVideo
import Network
import SwiftUI
import UIKit

private let clientKeychain = KeychainConfiguration.app(service: "com.macd.client")

/// The Macs paired with this iPhone, what each Mac on screen proved at its address, and the sheet that
/// pairs with, checks or connects to one of them. Trust comes from the TLS identity that `PairingClient` pins.
@MainActor
@Observable
final class PairingModel {
    /// What this iPhone knows about the Mac at one address.
    enum Standing: Equatable {
        /// No stored Mac matches this destination.
        case unpaired
        /// The identity check is running.
        case checking
        /// The check could not finish, so nothing is proven.
        case unreachable(PairingFailure)
        /// The Mac proved it is this stored Mac, and it still trusts this iPhone.
        case trusted(PairedDevice)
        /// Another identity answered: the stored Mac is not the one at this address.
        case mismatch
        /// The Mac proved it is a stored Mac that revoked this iPhone. That record is gone.
        case revoked
    }

    enum Step: Equatable {
        /// What the Mac is to this iPhone. The sheet follows its `Standing`.
        case overview
        case scanning(codeRejected: Bool)
        /// Waiting for the Mac to answer a pairing request.
        case connecting
        case awaitingApproval(VerificationCode)
        case paired(PairedDevice)
        case failed(PairingFailure)
        /// Opening and binding the two authorized session channels.
        case opening
        case connected(PairedDevice)
        /// The channel did not open or ended. `checking` while the Mac is asked whether it revoked this iPhone.
        case ended(PairedDevice, PairingFailure, checking: Bool)
    }

    private(set) var pairedMacs: [PairedDevice] = []
    private(set) var addressSaveFailed = false
    private(set) var isSavingAddress = false
    private var loadedDirectory = false
    private var directoryLoadFailed = false
    @ObservationIgnored private var directoryRevision: UInt64 = 0
    /// What each Mac on screen proved at its address. An address leaves when its Mac does,
    /// so a Mac that comes back is checked again.
    private(set) var checked: [NWEndpoint: Standing] = [:]
    /// The Mac whose sheet is open.
    private(set) var target: DiscoveredMac?
    private(set) var step = Step.overview
    enum AudioState {
        case off, connecting, playing, unavailable
    }

    private(set) var audioState = AudioState.off
    @ObservationIgnored private var audioPlayback: SystemAudioPlayback?
    @ObservationIgnored private var audioTask: Task<Void, Never>?
    let presentation = RemoteVideoPresentation()
    private(set) var hostStatus: SessionHostStatus?
    private var acknowledgedFirstPresentation = false

    var canSendPointerInput: Bool {
        presentation.state.phase == .live && acknowledgedFirstPresentation && hostStatus == .controlAvailable
    }

    var supportsExtendedControl: Bool { controlFormat.supportsExtendedInput }
    var supportsContinuousTouch: Bool { controlFormat.supportsContinuousTouch }
    /// Modifiers, Tab and Escape need a Mac that negotiated the newest control kind.
    var supportsKeyboardShortcuts: Bool { controlFormat.supportsKeyboardShortcuts }

    private var controlFormat: PointerControlFormat {
        switch session?.controlKind {
        case .controlV4: .keyboardShortcuts
        case .controlV3: .continuousTouch
        case .controlV2: .extended
        default: .legacy
        }
    }

    private let directory: PairedMacDirectory
    /// Opens this iPhone's identity, creating it the first time. Runs off the main actor.
    private let openIdentity: @Sendable () throws -> DeviceIdentity
    @ObservationIgnored private var identityTask: Task<DeviceIdentity, any Error>?
    /// The pairing or connection the sheet is running.
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var openingControl: AuthorizedChannel?
    @ObservationIgnored private var session: BoundSessionChannels?
    @ObservationIgnored private var diagnostics: VideoSessionDiagnostics?
    @ObservationIgnored private var pointerSender: PointerControlSender?
    @ObservationIgnored private var acknowledgement: Task<Void, Never>?
    @ObservationIgnored private var videoInterruption: (reason: VideoSessionDiagnostics.EndReason, deadline: Task<Void, Never>)?
    /// One identity check per Mac on screen.
    @ObservationIgnored private var checks: [NWEndpoint: Task<Standing?, Never>] = [:]
    @ObservationIgnored private var visible: [DiscoveredMac] = []
    /// Changes whenever a run is cancelled or replaced, so late callbacks from an old run are ignored.
    @ObservationIgnored private var generation = 0

    init() {
        #if DEBUG
        // `--ephemeral-pairing-for-testing`: automated runs keep everything in memory and never touch the keychain.
        if ProcessInfo.processInfo.arguments.contains("--ephemeral-pairing-for-testing") {
            directory = PairedMacDirectory(store: InMemoryPairedDeviceStore())
            openIdentity = { try DeviceIdentity.ephemeral() }
            return
        }
        #endif
        directory = PairedMacDirectory(store: KeychainPairedDeviceStore(configuration: clientKeychain))
        openIdentity = { try KeychainIdentityStore(configuration: clientKeychain).loadOrCreate(commonName: "Mac D") }
    }

    /// Reads the stored Macs. Keychain calls never run on the main actor.
    func load() async {
        directoryLoadFailed = false
        do {
            apply(try await directory.read())
            reconcile()
        } catch {
            if !loadedDirectory { directoryLoadFailed = true }
        }
    }

    /// The Macs now on screen. Each one with stored candidates is checked once while it stays.
    func updateVisible(_ macs: [DiscoveredMac]) {
        visible = macs
        reconcile()
    }

    /// What this iPhone knows about the Mac at that address. Only a check that passed gives the seal.
    func standing(of mac: DiscoveredMac) -> Standing {
        if mac.directAddress != nil, !loadedDirectory {
            return directoryLoadFailed ? .unreachable(.pairedMacsUnavailable) : .checking
        }
        if let standing = checked[mac.id] { return standing }
        // The check has not run at this address, so nothing is proven.
        return candidates(for: mac).isEmpty ? .unpaired : .unreachable(.unverifiable.at(mac))
    }

    func open(_ mac: DiscoveredMac) {
        cancelRun()
        target = mac
        step = .overview
        addressSaveFailed = false
        reconcile()
    }

    /// Never send an invitation to a known Mac just to add a new route.
    func open(_ code: DirectPairingCode) {
        let destination = code.destination(among: pairedMacs)
        let name: String? = if case .verify(let device) = destination { device.name } else { nil }
        let mac = DiscoveredMac(address: code.address, name: name, expectedFingerprint: code.invitation.hostFingerprint)
        open(mac)
        // If the keychain is unavailable, the overview handles retry. Never assume a new pairing.
        guard loadedDirectory else { return }
        switch destination {
        case .verify: break // reconcile() checks the saved identity at the scanned address.
        case .pair: pair(with: code.invitation, at: mac)
        case .addressInUse: step = .failed(.addressInUse)
        }
    }

    /// Dismisses the sheet and stops the running task. The last step stays, so the sheet does not change while it slides away.
    func close() {
        cancelRun()
        target = nil
        reconcile()
    }

    /// Stops the running task, closes the session and goes back to the Mac. «Desconectar» does the same.
    func cancel() {
        cancelRun()
        step = .overview
    }

    /// The app entered the background: an opening or active session closes.
    func endSession() {
        switch step {
        case .opening, .connected:
            cancelRun(reason: .backgrounded)
            step = .overview
        default: break
        }
    }

    /// Asks the Mac at the sheet's address who it is, once more.
    func recheck() {
        guard let target, shown.contains(where: { $0.id == target.id }) else { return }
        if target.directAddress != nil, !loadedDirectory {
            Task { await load() }
            return
        }
        guard !candidates(for: target).isEmpty else { return }
        startCheck(of: target)
    }

    /// Opens and binds both authorized channels to the same pinned Mac at this address.
    func connect(to device: PairedDevice) {
        guard let target else { return }
        cancelRun()
        step = .opening
        let generation = generation
        let endpoint = target.id
        let connectUptime = DispatchTime.now().uptimeNanoseconds
        run = Task {
            do {
                let client = try await makeClient()
                let session = try await bindCompatibleSession(using: client, to: device, at: endpoint, generation: generation)
                guard isCurrent(generation) else {
                    session.close()
                    return
                }
                openingControl = nil
                self.session = session
                diagnostics = VideoSessionDiagnostics.configured(sessionID: session.diagnosticsID, side: .client)
                diagnostics?.record(.sessionStarted, atUptimeNanoseconds: connectUptime)
                guard let status = try await SessionHostStatus.read(from: session.control, timeout: 10) else {
                    diagnostics?.end(.controlEOF)
                    throw PairingFailure.closed
                }
                guard isCurrent(generation) else { return }
                if let failure = status.sessionFailure {
                    diagnostics?.end(status == .screenRecordingPermissionRequired ? .permissionLost : .hostUnavailable)
                    throw failure
                }
                begin(session, status: status, at: target, generation: generation)
            } catch {
                await openingFailed(error, device: device, at: target, generation: generation)
            }
        }
    }

    private func bindCompatibleSession(
        using client: PairingClient, to device: PairedDevice, at endpoint: NWEndpoint, generation: Int
    ) async throws -> BoundSessionChannels {
        // Newest first. A Mac that predates a kind closes it before sending anything, and the next one is tried.
        for kind in ChannelKind.sessionControlKinds where kind != .control {
            do {
                return try await bindSession(kind, using: client, to: device, at: endpoint, generation: generation)
            } catch SessionChannelBinding.NegotiationError.unsupportedControlVersion {
                continue
            }
        }
        return try await bindSession(.control, using: client, to: device, at: endpoint, generation: generation)
    }

    private func bindSession(
        _ kind: ChannelKind, using client: PairingClient, to device: PairedDevice,
        at endpoint: NWEndpoint, generation: Int
    ) async throws -> BoundSessionChannels {
        guard isCurrent(generation) else { throw CancellationError() }
        openingControl = nil
        let channel = try await client.openChannel(kind, to: device, at: endpoint)
        guard isCurrent(generation) else {
            channel.close()
            throw CancellationError()
        }
        openingControl = channel
        return try await SessionChannelBinding.connect(control: channel) {
            try await client.openChannel(.video, to: device, at: endpoint)
        }
    }

    func startScanning() {
        cancelRun()
        step = .scanning(codeRejected: false)
    }

    /// Receives every string the scanner reads. Strings that are not Mac D codes keep the scanner open.
    func handleScan(_ string: String) {
        guard case .scanning = step, let target else { return }
        // This scanner already has a destination. A QR may supply an invitation but cannot redirect it.
        guard let code = PairingCode(string: string) ?? DirectPairingCode(string: string)?.invitation else {
            step = .scanning(codeRejected: true)
            return
        }
        if let expected = target.expectedFingerprint, expected != code.hostFingerprint {
            step = .failed(PairingFailure.pairing(.identityMismatch).at(target))
            return
        }
        if let address = target.directAddress, let assigned = savedMac(at: address),
           assigned.fingerprint != code.hostFingerprint {
            step = .failed(.addressInUse)
            return
        }
        pair(with: code, at: target)
    }

    private func pair(with code: PairingCode, at mac: DiscoveredMac) {
        cancelRun()
        step = .connecting
        let generation = generation
        run = Task {
            do {
                let client = try await makeClient()
                // The callback runs off the main actor, so it hops back before touching the state.
                let device = try await client.pair(code: code, at: mac.id, hostName: mac.directAddress == nil ? mac.name : "") { verification in
                    Task { @MainActor in self.awaitApproval(verification, generation: generation) }
                }
                try await remember(device, at: mac)
                if !Task.isCancelled { step = .paired(device) }
            } catch {
                if let failure = failure(from: error, verifying: false) { step = .failed(failure.at(mac)) }
            }
        }
    }

    private func awaitApproval(_ code: VerificationCode, generation: Int) {
        guard generation == self.generation, case .connecting = step else { return }
        step = .awaitingApproval(code)
    }

    // MARK: Session

    private func begin(_ session: BoundSessionChannels, status: SessionHostStatus, at mac: DiscoveredMac, generation: Int) {
        hostStatus = status
        record(.trusted(session.peer), for: mac)
        let control = session.control
        let video = session.video
        pointerSender = PointerControlSender(format: controlFormat, write: { try await control.write($0) }) { [weak self] error in
            let reason: VideoSessionDiagnostics.EndReason = (error as? PointerControlSender.Failure) == .queueFull
                ? .controlQueueFull : .controlWriteFailed
            self?.sessionEnded(generation: generation, reason: reason)
        }
        presentation.onFirstPresentation = { [weak self] id in
            self?.firstPresented(id, generation: generation)
        }
        presentation.startReceiving(session.id, diagnostics: diagnostics, read: { try await video.read() }) { [weak self] _, failure in
            self?.videoEnded(generation: generation, reason: failure == nil ? .videoEOF : .videoReadFailed)
        }
        step = .connected(session.peer)

        run = Task { [weak self] in
            do {
                while let status = try await SessionHostStatus.read(from: control) {
                    guard let self, self.isCurrent(generation) else { return }
                    if let failure = status.sessionFailure {
                        let reason: VideoSessionDiagnostics.EndReason = status == .screenRecordingPermissionRequired
                            ? .permissionLost : .hostUnavailable
                        self.sessionEnded(generation: generation, failure: failure, reason: reason)
                        return
                    }
                    if status == .accessibilityPermissionRequired { self.pointerSender?.discardQueuedInputs() }
                    self.hostStatus = status
                }
                self?.sessionEnded(generation: generation, reason: .controlEOF)
            } catch {
                self?.sessionEnded(generation: generation, reason: .controlReadFailed)
            }
        }
    }

    func toggleAudio() {
        if audioTask != nil { stopAudio(); return }
        guard case .connected = step, presentation.state.phase == .live, let session, let target else { return }
        audioState = .connecting
        diagnostics?.record(.audioRequested)
        audioTask = Task { [self] in
            do {
                let client = try await makeClient()
                try Task.checkCancellation()
                let channel = try await client.openChannel(.systemAudio, to: session.peer, at: target.id)
                let io = try await session.bindAudio(channel, as: .client)
                defer { session.closeAudio(io) }
                try Task.checkCancellation()
                diagnostics?.record(.audioBound)
                let playback = try SystemAudioPlayback(onFirstRender: { [weak self] player in
                    guard let self, self.audioPlayback === player else { return }
                    self.audioState = .playing
                    self.diagnostics?.record(.audioRendered)
                }) { [weak self] failed in
                    guard let self, self.audioPlayback === failed else { return }
                    self.diagnostics?.record(.audioFailed)
                    self.stopAudio()
                    self.audioState = .unavailable
                }
                audioPlayback = playback
                defer { playback.stop() }
                var firstPacket = true
                while let packet = try await SystemAudioPacket.read(from: { try await io.read(maximumLength: $0) }) {
                    try Task.checkCancellation()
                    if firstPacket {
                        diagnostics?.record(.audioReceived, timestamp: packet.presentationTimeStamp, bytes: packet.samples.count)
                        firstPacket = false
                    }
                    try playback.enqueue(packet, matching: presentation.presentationAnchor)
                }
            } catch {
                // A transport or playback failure affects only this optional stream.
            }
            guard !Task.isCancelled, self.session === session else { return }
            diagnostics?.record(.audioFailed)
            stopAudio()
            audioState = .unavailable
        }
    }

    private func stopAudio() {
        audioTask?.cancel()
        audioTask = nil
        session?.closeAudio()
        audioPlayback?.stop()
        audioPlayback = nil
        audioState = .off
    }

    private func firstPresented(_ id: UUID, generation: Int) {
        guard isCurrent(generation), session?.id == id, let pointerSender else { return }
        acknowledgement = Task { [weak self] in
            do {
                try await pointerSender.acknowledgeFirstPresentation()
                guard let self, self.isCurrent(generation) else { return }
                self.acknowledgement = nil
                guard self.presentation.state.sessionID == id else { return }
                self.acknowledgedFirstPresentation = true
                self.diagnostics?.record(.firstFrameAcknowledged)
            } catch {
                self?.sessionEnded(generation: generation, reason: .controlWriteFailed)
            }
        }
    }

    private func videoEnded(generation: Int, reason: VideoSessionDiagnostics.EndReason) {
        guard isCurrent(generation), case .connected = step, let session, videoInterruption == nil else { return }
        // The viewer has already removed the image. Keep the control reader alive briefly because
        // the host may send a permission notice after the independent video channel has closed.
        stopAudio()
        pointerSender?.discardQueuedInputs(preservingTouchCancellation: true)
        session.video.close()
        let deadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            self?.sessionEnded(generation: generation, reason: reason)
        }
        videoInterruption = (reason, deadline)
    }

    func sendTrackpadEvent(_ event: TrackpadEvent, in sessionID: UUID?) {
        guard let sessionID, session?.id == sessionID, canSendPointerInput else { return }
        try? pointerSender?.enqueue(event)
    }

    @discardableResult
    func sendExtendedInput(_ message: PointerControlMessage, in sessionID: UUID?) -> Bool {
        guard let sessionID, session?.id == sessionID, supportsExtendedControl, let pointerSender else { return false }
        if !canSendPointerInput {
            guard case .directTouch(.cancelled, _) = message else { return false }
        }
        do {
            try pointerSender.enqueueExtended(message)
            return true
        } catch {
            return false
        }
    }

    /// A Mac that no longer trusts this iPhone, or is not the stored one, says so. Anything else can be retried.
    private func openingFailed(_ error: any Error, device: PairedDevice, at mac: DiscoveredMac, generation: Int) async {
        guard isCurrent(generation), !(error is CancellationError) else { return }
        let openedControl = openingControl != nil || session != nil
        closeSession(interrupted: false, reason: .controlReadFailed)
        switch error as? PairingError {
        case .identityMismatch?:
            record(.mismatch, for: mac)
            step = .overview
        case .notTrusted?:
            let removed = await forget(device)
            guard isCurrent(generation) else { return }
            record(removed ? .revoked : .unreachable(.unverifiable.at(mac)), for: mac)
            step = .overview
        default:
            let cause = failure(from: error, verifying: true) ?? .connectionFailed
            if openedControl, cause == .closed || cause == .connectionFailed {
                recheckAfterSessionEnd(device: device, at: mac, failure: cause.at(mac))
            } else {
                step = .ended(device, cause.at(mac), checking: false)
            }
        }
    }

    /// The Mac or the network ended the channel. Asks the Mac who answers now: if it revoked this iPhone,
    /// the sheet says so. Any other answer, or none, leaves the person to connect again.
    private func sessionEnded(generation: Int, failure: PairingFailure = .closed, reason: VideoSessionDiagnostics.EndReason) {
        guard generation == self.generation, case .connected(let device) = step, let target else { return }
        // A failed input write can race a terminal status already arriving on the control reader.
        if videoInterruption != nil, reason == .controlWriteFailed { return }
        let endReason = failure == .closed ? (videoInterruption?.reason ?? reason) : reason
        cancelRun(interrupted: true, reason: endReason)
        recheckAfterSessionEnd(device: device, at: target, failure: failure)
    }

    private func recheckAfterSessionEnd(device: PairedDevice, at mac: DiscoveredMac, failure: PairingFailure) {
        step = .ended(device, failure, checking: true)
        let generation = self.generation
        let check = startCheck(of: mac)
        run = Task {
            let standing = await check.value
            guard isCurrent(generation) else { return }
            step = standing == .revoked || standing == .mismatch ? .overview : .ended(device, failure, checking: false)
        }
    }

    private func cancelRun(interrupted: Bool = false, reason: VideoSessionDiagnostics.EndReason = .userDisconnected) {
        generation += 1
        run?.cancel()
        run = nil
        closeSession(interrupted: interrupted, reason: reason)
    }

    private func closeSession(interrupted: Bool, reason: VideoSessionDiagnostics.EndReason) {
        stopAudio()
        videoInterruption?.deadline.cancel()
        videoInterruption = nil
        diagnostics?.end(reason)
        diagnostics = nil
        acknowledgedFirstPresentation = false
        hostStatus = nil
        acknowledgement?.cancel()
        acknowledgement = nil
        pointerSender?.close()
        pointerSender = nil
        presentation.onFirstPresentation = nil
        if let session {
            presentation.end(session.id, interrupted: interrupted)
            session.close()
            self.session = nil
        }
        openingControl?.close()
        openingControl = nil
    }

    /// False once the run was cancelled or replaced, so its late results are ignored.
    private func isCurrent(_ generation: Int) -> Bool {
        !Task.isCancelled && generation == self.generation
    }

    private func makeClient() async throws -> PairingClient {
        PairingClient(identity: try await loadIdentity(), deviceName: UIDevice.current.name)
    }

    /// The identity is created on first use and then cached. Concurrent callers share a single load.
    private func loadIdentity() async throws -> DeviceIdentity {
        let openIdentity = openIdentity
        let task = identityTask ?? Task.detached { try openIdentity() }
        identityTask = task
        do {
            return try await task.value
        } catch {
            identityTask = nil
            throw PairingFailure.identityUnavailable
        }
    }

    /// Saves the approved Mac and marks its address as verified: the pairing already pinned the identity in the code.
    /// The list is updated even if the run was cancelled meanwhile, because the keychain changed.
    private func remember(_ device: PairedDevice, at mac: DiscoveredMac) async throws {
        do {
            apply(try await directory.remember(device, at: mac.directAddress))
        } catch PairedMacDirectory.ChangeError.addressInUse {
            throw PairingFailure.addressInUse
        } catch {
            throw mac.directAddress == nil ? PairingFailure.notSaved : PairingFailure.directPairingNotSaved
        }
        checks.removeValue(forKey: mac.id)?.cancel()
        record(.trusted(device), for: mac)
        reconcile()
    }

    // MARK: Identity checks

    func savedMac(at address: DirectAddress) -> PairedDevice? {
        pairedMacs.first { $0.directAddress == address }
    }

    func saveAddress(of mac: DiscoveredMac, for device: PairedDevice, thenConnect: Bool = false) async {
        guard let address = mac.directAddress, case .trusted(let verified) = standing(of: mac),
              target == mac, verified.fingerprint == device.fingerprint, !isSavingAddress else { return }
        let generation = generation
        isSavingAddress = true
        addressSaveFailed = false
        defer { isSavingAddress = false }
        do {
            apply(try await directory.saveAddress(address, for: verified))
            if thenConnect, generation == self.generation, target == mac, case .overview = step,
               case .trusted(let current) = standing(of: mac), current.fingerprint == verified.fingerprint {
                connect(to: verified)
            }
        } catch {
            if target?.id == mac.id { addressSaveFailed = true }
        }
    }

    func forgetAddress(of device: PairedDevice) async -> Bool {
        guard let address = device.directAddress else { return true }
        do {
            apply(try await directory.forgetAddress(address, of: device.fingerprint))
            return true
        } catch {
            return false
        }
    }

    private func apply(_ snapshot: PairedMacDirectory.Snapshot) {
        guard snapshot.revision >= directoryRevision else { return }
        directoryRevision = snapshot.revision
        pairedMacs = snapshot.devices
        let fingerprints = Set(snapshot.devices.map(\.fingerprint))
        for (endpoint, standing) in checked {
            if case .trusted(let device) = standing, !fingerprints.contains(device.fingerprint) {
                checked[endpoint] = .revoked
            }
        }
        loadedDirectory = true
        directoryLoadFailed = false
    }

    /// A saved TCP destination pins its associated Mac. A new destination can prove any paired identity.
    /// For Bonjour, the advertised name narrows the search.
    private func candidates(for mac: DiscoveredMac) -> [PairedDevice] {
        if let address = mac.directAddress {
            let candidates = PairedMacDirectory.candidates(at: address, among: pairedMacs)
            guard let expected = mac.expectedFingerprint else { return candidates }
            return candidates.filter { $0.fingerprint == expected }
        }
        return pairedMacs.filter { $0.name == mac.name }
    }

    private var shown: [DiscoveredMac] {
        if let target, target.directAddress != nil { return visible + [target] }
        return visible
    }

    /// Forgets the Macs that left the screen, and checks once each Mac on screen that has candidates.
    private func reconcile() {
        let endpoints = Set(shown.map(\.id))
        for id in Set(checks.keys).union(checked.keys) where !endpoints.contains(id) {
            checks.removeValue(forKey: id)?.cancel()
            checked[id] = nil
        }
        for mac in shown where checked[mac.id] == nil && !candidates(for: mac).isEmpty {
            startCheck(of: mac)
        }
    }

    /// Records what was proven at an address. A Mac that already left the screen keeps nothing.
    private func record(_ standing: Standing, for mac: DiscoveredMac) {
        guard shown.contains(where: { $0.id == mac.id }) else { return }
        checked[mac.id] = standing
    }

    /// Starts asking the Mac at the address who it is. Until it answers, nothing is proven.
    @discardableResult
    private func startCheck(of mac: DiscoveredMac) -> Task<Standing?, Never> {
        checks[mac.id]?.cancel()
        record(.checking, for: mac)
        let check = Task { await identify(mac) }
        checks[mac.id] = check
        return check
    }

    /// Asks the Mac at the address which of the candidates it is, and records the answer.
    /// A Mac that revoked this iPhone loses its record. Nil when cancelled.
    private func identify(_ mac: DiscoveredMac) async -> Standing? {
        let candidates = candidates(for: mac)
        guard !candidates.isEmpty else {
            record(.unpaired, for: mac)
            return .unpaired
        }
        let outcome: Standing
        do {
            let client = try await makeClient()
            switch try await client.identify(at: mac.id, among: candidates) {
            case .trusted(let device):
                // Another route can learn about a revocation while this check is in flight.
                let current = pairedMacs.first { $0.fingerprint == device.fingerprint }
                outcome = current.map(Standing.trusted) ?? .revoked
            case .revoked(let device):
                outcome = await forget(device) ? .revoked : .unreachable(.unverifiable.at(mac))
            }
        } catch {
            guard let unproven = unproven(by: error, at: mac) else { return nil }
            outcome = unproven
        }
        guard !Task.isCancelled else { return nil }
        record(outcome, for: mac)
        return outcome
    }

    /// What a failed check says about the address. Nil for cancellation, which is never shown.
    private func unproven(by error: any Error, at mac: DiscoveredMac) -> Standing? {
        guard !Task.isCancelled, !(error is CancellationError) else { return nil }
        switch error {
        case let error as PairingError:
            switch error {
            case .identityMismatch: return .mismatch
            case .localNetworkDenied: return .unreachable(.localNetworkDenied.at(mac))
            case .timedOut: return .unreachable(.timedOut.at(mac))
            default: return .unreachable(.unverifiable.at(mac))
            }
        case let failure as PairingFailure:
            return .unreachable(failure)
        default:
            return .unreachable(.unverifiable.at(mac))
        }
    }

    /// Deletes the record of a Mac that revoked this iPhone. The list is updated even if the caller was
    /// cancelled meanwhile, because the keychain changed.
    private func forget(_ device: PairedDevice) async -> Bool {
        guard let snapshot = try? await directory.removeRevoked(device) else { return false }
        apply(snapshot)
        return !pairedMacs.contains { $0.id == device.id }
    }

    /// Nil for cancellation, which is never shown.
    private func failure(from error: any Error, verifying: Bool) -> PairingFailure? {
        guard !Task.isCancelled, !(error is CancellationError) else { return nil }
        switch error {
        case let error as PairingError: return verifying ? .verification(error) : .pairing(error)
        case let error as PairingFailure: return error
        default: return .connectionFailed
        }
    }

    #if DEBUG
    @ObservationIgnored private var testRequest = TestRequest(arguments: ProcessInfo.processInfo.arguments)

    /// `--pair-code-for-testing <code>`: when the Mac named by `--pair-target-for-testing` first appears,
    /// opens its sheet and pairs with that code, skipping the camera.
    func runTestRequest(with macs: [DiscoveredMac]) {
        guard let request = testRequest, let mac = macs.first(where: { $0.name == request.target }) else { return }
        testRequest = nil
        open(mac)
        startScanning()
        handleScan(request.code)
    }
    #endif
}

#if DEBUG
private struct TestRequest {
    let code: String
    let target: String

    init?(arguments: [String]) {
        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
            return arguments[index + 1]
        }
        guard let code = value(after: "--pair-code-for-testing") else { return nil }
        self.code = code
        target = value(after: "--pair-target-for-testing") ?? "Mac D QA"
    }
}
#endif

/// Why a pairing or an identity check ended, in words for the person.
struct PairingFailure: Error, Equatable {
    var symbol = "exclamationmark.triangle.fill"
    let title: String
    let message: String
    /// The only fix is the Local Network switch in Settings.
    var opensSettings = false

    static let identityUnavailable = PairingFailure(
        title: "No se pudo preparar este iPhone",
        message: "Mac D no pudo abrir la identidad de este iPhone en el llavero. Cierra la app e inténtalo de nuevo."
    )
    static let notSaved = PairingFailure(
        title: "No se pudo guardar el emparejamiento",
        message: "La Mac lo aprobó, pero este iPhone no pudo guardarlo. Vuelve a emparejar."
    )
    static let directPairingNotSaved = PairingFailure(
        title: "No se pudo guardar el emparejamiento",
        message: "La Mac lo aprobó, pero este iPhone no pudo guardar la huella y su dirección. Vuelve a emparejar."
    )
    static let pairedMacsUnavailable = PairingFailure(
        title: "No se pudieron leer las Macs emparejadas",
        message: "Comprueba el acceso al llavero y vuelve a intentarlo."
    )
    static let addressInUse = PairingFailure(
        symbol: "exclamationmark.shield.fill",
        title: "Esta dirección corresponde a otra Mac",
        message: "Si quieres usarla con una Mac distinta, cierra la ficha y olvida la dirección guardada antes de emparejar."
    )
    static let unknownAddress = PairingFailure(
        symbol: "exclamationmark.shield.fill",
        title: "La Mac de esta dirección no está emparejada",
        message: "Si es la Mac que quieres conectar, escanea un código nuevo y aprueba el emparejamiento en la Mac."
    )
    static let localNetworkDenied = PairingFailure(
        title: "Activa el permiso de red local",
        message: "En Ajustes, permite que Mac D acceda a la red local para encontrar tu Mac.",
        opensSettings: true
    )
    static let screenRecordingPermissionRequired = PairingFailure(
        title: "La Mac necesita permiso para compartir su pantalla",
        message: "Concede a Mac D el permiso de grabación de pantalla en Ajustes del Sistema de tu Mac."
    )
    static let screenSharingUnavailable = PairingFailure(
        title: "La pantalla de la Mac no está disponible",
        message: "Abre Mac D en tu Mac para consultar el estado."
    )
    static let connectionFailed = PairingFailure(
        title: "No se pudo conectar con la Mac",
        message: "Comprueba que ambos equipos estén en la misma red y que Mac D esté visible en tu Mac."
    )
    static let timedOut = PairingFailure(
        title: "La Mac no respondió a tiempo",
        message: "Comprueba que Mac D siga abierto en tu Mac e inténtalo de nuevo."
    )
    static let notTrusted = PairingFailure(
        title: "La Mac ya no reconoce este iPhone",
        message: "Vuelve a emparejarlo."
    )
    /// A check that could not reach the Mac: nothing is proven, and nothing is disproven either.
    static let unverifiable = PairingFailure(
        title: "No se pudo comprobar la identidad",
        message: "Comprueba que la Mac esté visible y en la misma red."
    )
    /// Another identity answered at the address of a stored Mac.
    static let otherMac = PairingFailure(
        symbol: "exclamationmark.shield.fill",
        title: "Esta Mac no es la que emparejaste",
        message: "Otro equipo usa el mismo nombre. No se estableció la conexión."
    )
    static let revoked = PairingFailure(
        symbol: "xmark.shield.fill",
        title: "La Mac revocó el acceso de este iPhone",
        message: "Vuelve a emparejarlo con un código nuevo."
    )
    /// An open channel ended. The title says it all, so there is no message.
    static let closed = PairingFailure(title: "Se cerró la conexión con la Mac", message: "")

    func at(_ mac: DiscoveredMac) -> PairingFailure {
        guard mac.directAddress != nil else { return self }
        if self == .connectionFailed || self == .unverifiable || self == .timedOut {
            return PairingFailure(title: title, message: "Comprueba que la Mac esté despierta y que «Desde otra red» siga activo. Si estás fuera de casa, conecta la VPN en ambos equipos.")
        }
        if self == Self.pairing(.identityMismatch) {
            return PairingFailure(symbol: symbol, title: title, message: "Comprueba la dirección de la Mac y vuelve a escanear su código.")
        }
        return self
    }

    static func pairing(_ error: PairingError) -> PairingFailure {
        switch error {
        case .identityMismatch:
            PairingFailure(
                symbol: "exclamationmark.shield.fill",
                title: "La Mac seleccionada no coincide con el código",
                message: "Puede ser otro equipo con el mismo nombre. Comprueba que elegiste tu Mac y vuelve a escanear."
            )
        case .rejected:
            PairingFailure(
                title: "La Mac rechazó la solicitud",
                message: "Si fue un error, genera otro código en tu Mac e inténtalo de nuevo."
            )
        case .expired:
            PairingFailure(title: "El código caducó", message: "Genera otro en tu Mac.")
        case .alreadyUsed:
            PairingFailure(title: "Este código ya se usó", message: "Cada código sirve una sola vez. Genera otro en tu Mac.")
        case .invalidCode:
            PairingFailure(title: "La Mac no aceptó el código", message: "Genera otro en tu Mac y vuelve a escanear.")
        case .notTrusted:
            .notTrusted
        case .hostFailure:
            PairingFailure(
                title: "La Mac no pudo guardar el emparejamiento",
                message: "Genera otro código en tu Mac e inténtalo de nuevo."
            )
        case .localNetworkDenied:
            .localNetworkDenied
        case .timedOut:
            .timedOut
        case .connectionFailed, .protocolViolation:
            .connectionFailed
        }
    }

    /// Connecting to a paired Mac words an identity mismatch differently. The pairing-only errors cannot happen here.
    static func verification(_ error: PairingError) -> PairingFailure {
        switch error {
        case .identityMismatch: .otherMac
        case .notTrusted: .notTrusted
        case .localNetworkDenied: .localNetworkDenied
        case .timedOut: .timedOut
        default: .connectionFailed
        }
    }
}

private extension SessionHostStatus {
    var sessionFailure: PairingFailure? {
        switch self {
        case .controlAvailable, .accessibilityPermissionRequired: nil
        case .screenRecordingPermissionRequired: .screenRecordingPermissionRequired
        case .screenSharingUnavailable: .screenSharingUnavailable
        }
    }
}

extension PairingModel.Step {
    /// The person is waiting on the Mac, or is connected to it, so the screen must not lock and cut the connection.
    var keepsScreenAwake: Bool {
        switch self {
        case .connecting, .awaitingApproval, .opening, .connected: true
        default: false
        }
    }

    /// Spoken by VoiceOver when the step appears, because the layout changes without moving focus.
    /// The overview speaks the `Standing` of its Mac instead.
    var announcement: String? {
        switch self {
        case .scanning(codeRejected: true): "Este código no es de Mac D."
        case .awaitingApproval(let code): "Confirma en tu Mac. Comprueba que la Mac muestre el código \(code.spoken)."
        case .paired(let device): "«\(device.name)» quedó emparejada"
        case .connected(let device): "Conectada con «\(device.name)»"
        case .failed(let failure), .ended(_, let failure, checking: false): failure.title
        default: nil
        }
    }
}

extension PairingModel.Standing {
    var isTrusted: Bool {
        if case .trusted = self { true } else { false }
    }

    /// The row's status. The seal appears only after this iPhone verified the identity of the Mac that answered.
    var label: String {
        switch self {
        case .trusted: "Emparejada"
        case .checking, .unreachable: "Por verificar"
        case .unpaired, .mismatch, .revoked: "Por emparejar"
        }
    }

    /// What tapping the row opens.
    var hint: String {
        switch self {
        case .trusted, .checking, .unreachable: "Abre los detalles de esta Mac."
        case .unpaired, .mismatch, .revoked: "Abre el emparejamiento."
        }
    }

    var announcement: String? {
        switch self {
        case .trusted: "Identidad verificada"
        case .unreachable(let failure): failure.title
        case .mismatch: PairingFailure.otherMac.title
        case .revoked: PairingFailure.revoked.title
        case .unpaired, .checking: nil
        }
    }
}

extension PairingModel {
    /// What VoiceOver says when the sheet changes without moving focus.
    var announcement: String? {
        if case .overview = step { return target.flatMap { standing(of: $0).announcement } }
        return step.announcement
    }
}

private extension VerificationCode {
    /// The digits apart, so VoiceOver reads them one by one.
    var spoken: String { digits.map { String($0) }.joined(separator: " ") }
}

struct PairingSheet: View {
    let model: PairingModel
    let mac: DiscoveredMac
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .title) private var iconSize = 40.0
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize = 48.0

    private var accent: Color { colorScheme.macDAccent }
    private var isConnected: Bool { if case .connected = model.step { true } else { false } }

    var body: some View {
        ZStack {
            if case .connected(let device) = model.step {
                RemoteSessionView(model: model, device: device)
            } else {
                NavigationStack {
                    sheetContent
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbarVisibility(.visible, for: .navigationBar)
                        .toolbar { sheetToolbar }
                }
                .tint(accent)
            }
        }
        .presentationDragIndicator(isConnected ? .hidden : .visible)
        .interactiveDismissDisabled(isConnected)
        .onChange(of: model.step.keepsScreenAwake, initial: true) { _, keepsAwake in
            UIApplication.shared.isIdleTimerDisabled = keepsAwake
        }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: model.announcement) { _, message in
            if let message {
                UIAccessibility.post(notification: .announcement, argument: message)
            }
        }
    }

    @ViewBuilder
    private var sheetContent: some View {
        if case .scanning(let codeRejected) = model.step {
            QRCodeScannerView(codeRejected: codeRejected, onCode: model.handleScan)
                .navigationTitle("Escanea el código")
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    content
                }
                .frame(maxWidth: 460, alignment: .leading)
                .padding(.horizontal, 24)
                .padding(.vertical, 32)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle(Text(verbatim: mac.name))
        }
    }

    @ToolbarContentBuilder
    private var sheetToolbar: some ToolbarContent {
        switch model.step {
        case .scanning, .connecting, .awaitingApproval, .opening:
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancelar", role: .cancel, action: model.cancel)
                    .keyboardShortcut(.cancelAction)
            }
        case .paired:
            ToolbarItem(placement: .confirmationAction) {
                Button("Listo", action: model.close)
                    .keyboardShortcut(.cancelAction)
            }
        default:
            ToolbarItem(placement: .cancellationAction) {
                Button("Cerrar", action: model.close)
                    .keyboardShortcut(.cancelAction)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.step {
        case .overview:
            overview(model.standing(of: mac))

        case .connecting, .opening:
            header("Conectando…", busy: true)

        case .awaitingApproval(let code):
            header("Confirma en tu Mac", symbol: "macbook.and.iphone")
            Text(verbatim: code.description)
                .font(.system(size: codeSize, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(accent.opacity(0.08), in: .rect(cornerRadius: 20))
                .accessibilityLabel("Código de verificación")
                .accessibilityValue(code.spoken)
            Text("Comprueba que el código coincida y elige **Aprobar** en tu Mac.")
                .foregroundStyle(.secondary)

        case .paired(let device):
            header("Emparejada", symbol: "checkmark.seal.fill")
            fingerprint(device)
            if mac.directAddress != nil {
                Text(verbatim: device.name).font(.headline)
                Text("Dirección guardada").foregroundStyle(.secondary)
                primaryButton("Conectar") { model.connect(to: device) }
            }

        case .failed(let failure):
            header(failure.title, failure.message, symbol: failure.symbol, symbolColor: .orange)
            if failure.opensSettings {
                primaryButton("Abrir Ajustes", action: openSettings)
            } else if failure != .addressInUse {
                primaryButton("Volver a escanear", systemImage: "qrcode.viewfinder", action: model.startScanning)
            }

        case .scanning, .connected:
            EmptyView()

        case .ended(let device, let failure, let checking):
            header(failure.title, failure.message, symbol: failure.symbol, symbolColor: .orange)
            if checking {
                ProgressView("Comprobando identidad…")
                    .tint(accent)
            } else if failure.opensSettings {
                primaryButton("Abrir Ajustes", action: openSettings)
            } else {
                primaryButton("Volver a conectar") { model.connect(to: device) }
            }
        }
    }

    /// The Mac as the last identity check left it.
    @ViewBuilder
    private func overview(_ standing: PairingModel.Standing) -> some View {
        switch standing {
        case .unpaired:
            header(
                "Empareja tu iPhone",
                "En tu Mac, abre Mac D en la barra de menús y elige Emparejar un iPhone. Después escanea el código que aparece.",
                symbol: "macbook"
            )
            primaryButton("Escanear código", systemImage: "qrcode.viewfinder", action: model.startScanning)

        case .trusted(let device):
            header("Emparejada", symbol: "checkmark.seal.fill")
            if mac.directAddress != nil { Text(verbatim: device.name).font(.headline) }
            fingerprint(device)
            if let address = mac.directAddress, model.savedMac(at: address)?.fingerprint != device.fingerprint {
                primaryButton("Guardar y conectar") {
                    Task { await model.saveAddress(of: mac, for: device, thenConnect: true) }
                }
                .disabled(model.isSavingAddress)
                Menu("Más opciones", systemImage: "ellipsis.circle") {
                    Button("Guardar sin conectar", systemImage: "bookmark") {
                        Task { await model.saveAddress(of: mac, for: device) }
                    }
                    Button("Conectar sin guardar", systemImage: "arrow.right") { model.connect(to: device) }
                    Button("Volver a emparejar", systemImage: "qrcode.viewfinder", action: model.startScanning)
                }
                .disabled(model.isSavingAddress)
                .frame(maxWidth: .infinity)
                if model.addressSaveFailed {
                    Text("No se pudo guardar la dirección. Vuelve a intentarlo.")
                        .foregroundStyle(.secondary)
                }
            } else {
                primaryButton("Conectar") { model.connect(to: device) }
                if mac.directAddress != nil {
                    Text("Dirección guardada").foregroundStyle(.secondary)
                }
                secondaryButton("Volver a emparejar", action: model.startScanning)
            }

        case .checking, .unreachable:
            header("Por verificar", symbol: "questionmark.circle", symbolColor: .secondary)
            if case .unreachable(let failure) = standing {
                resultCard(failure.symbol, .orange, failure.title, failure.message)
                if failure.opensSettings {
                    primaryButton("Abrir Ajustes", action: openSettings)
                    secondaryButton("Volver a comprobar", action: model.recheck)
                } else {
                    primaryButton("Volver a comprobar", action: model.recheck)
                }
            } else {
                ProgressView("Comprobando identidad…")
                    .tint(accent)
            }

        case .mismatch:
            if let address = mac.directAddress {
                if mac.expectedFingerprint != nil {
                    let failure = PairingFailure.pairing(.identityMismatch).at(mac)
                    header(failure.title, failure.message, symbol: failure.symbol, symbolColor: .orange)
                    secondaryButton("Volver a comprobar", action: model.recheck)
                } else if model.savedMac(at: address) == nil {
                    pairAgain(.unknownAddress, button: "Emparejar")
                } else {
                    header(PairingFailure.addressInUse.title, PairingFailure.addressInUse.message,
                           symbol: PairingFailure.addressInUse.symbol, symbolColor: .orange)
                    secondaryButton("Volver a comprobar", action: model.recheck)
                }
            } else {
                pairAgain(.otherMac, button: "Emparejar")
            }

        case .revoked:
            pairAgain(.revoked, button: "Emparejar de nuevo")
        }
    }

    /// A Mac that is not the stored one, or that revoked this iPhone, needs a new pairing.
    @ViewBuilder
    private func pairAgain(_ failure: PairingFailure, button: LocalizedStringKey) -> some View {
        header(failure.title, failure.message, symbol: failure.symbol, symbolColor: .orange)
        primaryButton(button, systemImage: "qrcode.viewfinder", action: model.startScanning)
    }

    private func header(
        _ title: String,
        _ message: String? = nil,
        symbol: String? = nil,
        symbolColor: Color? = nil,
        busy: Bool = false
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if busy {
                ProgressView()
                    .controlSize(.large)
                    .tint(accent)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: iconSize, weight: .light))
                    .foregroundStyle(symbolColor ?? accent)
                    .accessibilityHidden(true)
            }
            Text(verbatim: title)
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            if let message, !message.isEmpty {
                Text(verbatim: message)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func fingerprint(_ device: PairedDevice) -> some View {
        Text("Huella de la Mac: \(Text(verbatim: device.fingerprint.displayString).monospaced())")
            .font(.subheadline)
            .foregroundStyle(.secondary)
    }

    private func resultCard(_ symbol: String, _ color: Color, _ title: String, _ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: title)
                    .font(.headline)
                Text(verbatim: message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.1), in: .rect(cornerRadius: 16))
    }

    private func primaryButton(
        _ title: LocalizedStringKey,
        systemImage: String? = nil,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .foregroundStyle(colorScheme == .dark ? .black : .white)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
    }

    private func secondaryButton(_ title: LocalizedStringKey, action: @escaping @MainActor () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}
