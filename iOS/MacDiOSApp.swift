import dnssd
import MacDPairing
import MacDPointer
import MacDVideo
import Network
import SwiftUI
import UIKit

@main
struct MacDiOSApp: App {
    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--keyboard-demo-for-testing") {
                RemoteKeyboardDemo()
            } else {
                SetupView()
            }
            #else
            SetupView()
            #endif
        }
    }
}

struct RemoteSessionView: View {
    private enum InputMode: Hashable {
        case directTouch
        case trackpad
    }

    let model: PairingModel
    let device: PairedDevice
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @State private var inputMode = InputMode.directTouch
    @State private var showsKeyboard = false
    @State private var controls = SessionControlsVisibility()

    private var isLandscape: Bool { verticalSizeClass == .compact }
    /// In landscape the controls fade after a few seconds without touches, like a video player.
    private var autoHidesControls: Bool {
        isLandscape && !showsKeyboard && !voiceOverEnabled && model.presentation.state.phase == .live
    }
    private var showsControls: Bool { !autoHidesControls || controls.isVisible }
    private var usesTrackpad: Bool { inputMode == .trackpad || !model.supportsExtendedControl }
    private var showsInputOptions: Bool { model.supportsExtendedControl && model.canSendPointerInput }

    var body: some View {
        let sessionID = model.presentation.state.sessionID
        let onAppWindows: (() -> Void)? = showsInputOptions && model.supportsKeyboardShortcuts
            ? { showAppWindows(in: sessionID) } : nil
        let directInput = !usesTrackpad && model.canSendPointerInput
        let onVideoTap: ((CGPoint) -> Void)? = directInput && !model.supportsContinuousTouch
            ? { point in
                controls.noteInteraction()
                guard let position = PointerPosition(x: Double(point.x), y: Double(point.y)) else { return }
                model.sendExtendedInput(.directClick(position), in: sessionID)
            }
            : nil
        let onVideoTouch: ((RemoteVideoTouchPhase, CGPoint) -> Void)? = directInput && model.supportsContinuousTouch
            ? { phase, point in
                controls.noteInteraction()
                sendTouch(phase, at: point, in: sessionID)
            }
            : nil
        NavigationStack {
            RemoteSessionVideoView(
                presentation: model.presentation,
                deviceName: device.name,
                fillsScreen: isLandscape,
                isTyping: showsKeyboard,
                hidesChrome: !showsControls,
                onDisconnect: model.cancel,
                onVideoTap: onVideoTap,
                onVideoTouch: onVideoTouch,
                onReconnect: { model.connect(to: device) }
            )
            .toolbar {
                if !isLandscape && !showsKeyboard && model.presentation.state.phase == .live {
                    ToolbarItem(placement: .topBarLeading) { audioButton }
                }
                if !isLandscape && !showsKeyboard && model.presentation.isZoomed {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Quitar zoom", systemImage: "arrow.down.right.and.arrow.up.left",
                               action: model.presentation.resetZoom)
                            .labelStyle(.iconOnly)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !showsKeyboard && !isLandscape {
                    VStack(alignment: .leading, spacing: 8) {
                        if showsInputOptions { inputOptions }
                        if usesTrackpad {
                            RemoteTrackpad(onZoom: zoomVideo, onAppWindows: onAppWindows) { event in
                                model.sendTrackpadEvent(event, in: sessionID)
                            }
                            .disabled(!model.canSendPointerInput)
                        }
                        if model.hostStatus == .accessibilityPermissionRequired {
                            permissionHint
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 12)
                }
            }
            .overlay {
                if isLandscape && usesTrackpad && !showsKeyboard && model.canSendPointerInput {
                    RemoteTrackpad(showsInstructions: false, onZoom: { event in
                        controls.noteInteraction()
                        zoomVideo(event)
                    }, onAppWindows: onAppWindows) { event in
                        controls.noteInteraction()
                        model.sendTrackpadEvent(event, in: sessionID)
                    }
                    .ignoresSafeArea()
                }
            }
            .overlay(alignment: .topTrailing) {
                if isLandscape && !showsKeyboard && showsControls {
                    HStack(spacing: 8) {
                        if model.presentation.isZoomed {
                            Button(action: model.presentation.resetZoom) {
                                Image(systemName: "arrow.down.right.and.arrow.up.left")
                                    .font(.body.weight(.semibold))
                                    .frame(width: 44, height: 44)
                                    .background(.black.opacity(0.7), in: .circle)
                                    .contentShape(.circle)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(.white)
                            .accessibilityLabel("Quitar zoom")
                        }
                        if model.presentation.state.phase == .live { audioButton }
                        Button(action: model.cancel) {
                            Image(systemName: "xmark")
                                .font(.body.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .background(.black.opacity(0.7), in: .circle)
                                .contentShape(.circle)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.white)
                        .accessibilityLabel("Desconectar")
                    }
                    .padding(8)
                    .transition(.opacity)
                }
            }
            .overlay(alignment: .bottom) {
                if isLandscape && !showsKeyboard && showsControls {
                    if showsInputOptions {
                        inputOptions
                            .frame(maxWidth: 360)
                            .padding(8)
                            .background(.regularMaterial, in: .rect(cornerRadius: 12))
                            .padding(8)
                    } else if model.presentation.state.phase == .live &&
                                model.hostStatus == .accessibilityPermissionRequired {
                        permissionHint
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.black.opacity(0.8), in: .rect(cornerRadius: 12))
                            .padding(8)
                    }
                }
            }
            .overlay {
                // While the controls are hidden, the first touch only brings them back and reaches
                // nothing on the Mac, as in a video player. The next touches work as usual.
                if autoHidesControls && !controls.isVisible {
                    Color.clear
                        .contentShape(Rectangle())
                        .ignoresSafeArea()
                        .gesture(DragGesture(minimumDistance: 0).onChanged { _ in controls.noteInteraction() })
                }
            }
            .animation(.easeInOut(duration: 0.25), value: showsControls)
        }
        .persistentSystemOverlays(showsControls ? .automatic : .hidden)
        .onChange(of: autoHidesControls, initial: true) { _, enabled in controls.setEnabled(enabled) }
        .onDisappear { controls.setEnabled(false) }
        .background {
            // Typing goes straight to the Mac. The host draws nothing: iOS shows its keyboard and the bar above it.
            RemoteKeyboardHost(isActive: $showsKeyboard, supportsShortcuts: model.supportsKeyboardShortcuts) { event in
                model.sendExtendedInput(.keyboard(event), in: sessionID)
            }
            .frame(width: 0, height: 0)
        }
        .onChange(of: model.canSendPointerInput) { _, allowed in
            if !allowed { closeKeyboard() }
        }
        .onChange(of: sessionID) { closeKeyboard() }
    }

    /// Two fingers on the trackpad magnify the iPhone's view; nothing reaches the Mac.
    private func zoomVideo(_ event: TrackpadZoomEvent) {
        switch event {
        case .pinch(let scale, let location):
            model.presentation.zoomVideo(by: scale, aroundWindowPoint: location)
        case .pan(let dx, let dy):
            model.presentation.panVideo(by: CGPoint(x: dx, y: dy))
        case .ended:
            model.presentation.endVideoZoomGesture()
        }
    }

    private func sendTouch(_ phase: RemoteVideoTouchPhase, at point: CGPoint, in sessionID: UUID?) {
        guard let position = PointerPosition(x: Double(point.x), y: Double(point.y)) else { return }
        let touchPhase: DirectTouchPhase = switch phase {
        case .began: .began
        case .moved: .moved
        case .ended: .ended
        case .cancelled: .cancelled
        }
        model.sendExtendedInput(.directTouch(touchPhase, position), in: sessionID)
    }

    private var audioButton: some View {
        let label: LocalizedStringKey
        let icon: String
        switch model.audioState {
        case .off: (label, icon) = ("Audio", "speaker.slash")
        case .connecting: (label, icon) = ("Conectando audio", "ellipsis")
        case .playing: (label, icon) = ("Silenciar", "speaker.wave.2")
        case .unavailable: (label, icon) = ("Audio no disponible", "speaker.badge.exclamationmark")
        }
        return Button(action: model.toggleAudio) {
            Label(label, systemImage: icon)
                .font(.subheadline)
                .padding(.horizontal, 8)
                .frame(minHeight: 44)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isLandscape ? Color.white : Color.primary)
        .background(isLandscape ? Color.black.opacity(0.7) : .clear, in: .capsule)
        .accessibilityHint(model.audioState == .unavailable ? "Volver a intentar" : "")
    }

    private var inputOptions: some View {
        HStack(spacing: 10) {
            Picker("Control de la Mac", selection: $inputMode) {
                Text("Toque directo").tag(InputMode.directTouch)
                Text("Trackpad").tag(InputMode.trackpad)
            }
            .pickerStyle(.segmented)
            Button("Abrir teclado", systemImage: "keyboard") { showsKeyboard = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.bordered)
            if model.supportsKeyboardShortcuts { shortcutsMenu }
        }
    }

    /// Common macOS shortcuts, one tap each. They need a Mac that negotiated keyboard shortcuts.
    private var shortcutsMenu: some View {
        Menu {
            shortcutButton("Cambiar a la app anterior", systemImage: "square.stack", [.command], .named(.tab))
            shortcutButton("Mission Control", systemImage: "rectangle.3.group", [.control], .named(.up))
            Button("Ventanas de la app", systemImage: "macwindow.on.rectangle") {
                showAppWindows(in: model.presentation.state.sessionID)
            }
            shortcutButton("Escritorio anterior", systemImage: "arrow.left.square", [.control], .named(.left))
            shortcutButton("Escritorio siguiente", systemImage: "arrow.right.square", [.control], .named(.right))
            shortcutButton("Spotlight", systemImage: "magnifyingglass", [.command], .named(.space))
            Divider()
            shortcutButton("Cerrar ventana", systemImage: "xmark.square", [.command], .character("w"))
            shortcutButton("Salir de la app", systemImage: "power", [.command], .character("q"), role: .destructive)
        } label: {
            Label("Atajos de la Mac", systemImage: "command")
        }
        .menuOrder(.fixed)
        .labelStyle(.iconOnly)
        .buttonStyle(.bordered)
    }

    private func showAppWindows(in sessionID: UUID?) {
        controls.noteInteraction()
        model.sendExtendedInput(.keyboard(.appWindows), in: sessionID)
    }

    private func shortcutButton(
        _ title: LocalizedStringKey, systemImage: String, _ modifiers: RemoteKeyModifiers,
        _ key: RemoteShortcutKey, role: ButtonRole? = nil
    ) -> some View {
        Button(title, systemImage: systemImage, role: role) {
            controls.noteInteraction()
            model.sendExtendedInput(.keyboard(.shortcut(modifiers, key)), in: model.presentation.state.sessionID)
        }
    }

    private func closeKeyboard() {
        showsKeyboard = false
    }

    private var permissionHint: some View {
        Label("Activa Accesibilidad para Mac D en Ajustes del Sistema de tu Mac.", systemImage: "hand.raised")
            .font(.footnote)
    }
}

/// Fades the landscape session controls after a few seconds without touches.
@MainActor
@Observable
private final class SessionControlsVisibility {
    private(set) var isVisible = true
    @ObservationIgnored private var lastInteraction = ContinuousClock.now
    @ObservationIgnored private var timer: Task<Void, Never>?
    private static let hideDelay = Duration.seconds(3)

    /// Shows the controls and, when enabled, hides them again after `hideDelay` without touches.
    func setEnabled(_ enabled: Bool) {
        timer?.cancel()
        timer = nil
        isVisible = true
        lastInteraction = .now
        guard enabled else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self else { return }
                if self.isVisible, ContinuousClock.now - self.lastInteraction >= Self.hideDelay {
                    self.isVisible = false
                }
            }
        }
    }

    /// Every touch keeps the controls up. Cheap enough to call on each pointer movement.
    func noteInteraction() {
        lastInteraction = .now
        if !isVisible { isVisible = true }
    }
}

private struct SetupView: View {
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var discovery = MacDiscovery()
    @State private var pairing = PairingModel()
    @State private var enteringAddress = false
    @State private var failedToForgetAddress = false

    private var savedMacs: [PairedDevice] { pairing.pairedMacs.filter { $0.directAddress != nil } }
    private var hasRows: Bool { !discovery.macs.isEmpty || !savedMacs.isEmpty }

    var body: some View {
        NavigationStack {
            discoveryContent
                .navigationTitle("Mac D")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        if hasRows { remoteButton }
                    }
                }
                .navigationDestination(isPresented: $enteringAddress) {
                    DirectAddressForm(onScan: pairing.open) { address in
                        let assigned = pairing.savedMac(at: address)
                        pairing.open(DiscoveredMac(address: address, name: assigned?.name))
                    }
                }
        }
        .sheet(item: Binding(get: { pairing.target }, set: { if $0 == nil { pairing.close() } }),
               onDismiss: { enteringAddress = false }) { mac in
            PairingSheet(model: pairing, mac: mac)
                .presentationCompactAdaptation(horizontal: .automatic, vertical: .fullScreenCover)
        }
        .task { await pairing.load() }
        .alert("No se pudo olvidar la dirección", isPresented: $failedToForgetAddress) {
            Button("Aceptar", role: .cancel) {}
        } message: {
            Text("Comprueba el acceso al llavero y vuelve a intentarlo.")
        }
        .onChange(of: discovery.macs, initial: true) { _, macs in
            pairing.updateVisible(macs)
            #if DEBUG
            pairing.runTestRequest(with: macs)
            #endif
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                #if DEBUG
                if case .idle = discovery.status,
                   ProcessInfo.processInfo.arguments.contains("--browse-for-testing") {
                    discovery.restart()
                }
                #endif
                if case .permissionDenied = discovery.status {
                    // A scene can reactivate without passing through the background.
                    discovery.restart()
                } else {
                    discovery.resume()
                }
            case .background:
                pairing.endSession()
                discovery.pause()
            default:
                break
            }
        }
    }

    @ViewBuilder
    private var discoveryContent: some View {
        let macs = discovery.macs
        let saved = savedMacs
        if !hasRows {
            GeometryReader { geometry in
                ScrollView {
                    discoveryStatus
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        } else {
            List {
                if !saved.isEmpty {
                    Section("Macs guardadas") {
                        ForEach(saved) { device in
                            if let address = device.directAddress {
                                savedMacRow(device, at: address)
                            }
                        }
                    }
                }
                Section("Macs en tu red") {
                    if macs.isEmpty {
                        discoveryStatus
                            .frame(maxWidth: .infinity)
                    } else {
                        ForEach(macs, content: macRow)
                    }
                }
            }
            .listStyle(.insetGrouped)
        }
    }

    @ViewBuilder
    private var discoveryStatus: some View {
        switch discovery.status {
        case .idle:
            statusView(
                "Encuentra tu Mac",
                systemImage: "laptopcomputer.and.iphone",
                message: "Conecta ambos equipos al mismo Wi‑Fi. En la barra de menús de tu Mac, abre Mac D y activa «Misma red»."
            ) {
                searchButton("Buscar Macs")
            }
        case .searching:
            VStack(spacing: 16) {
                ProgressView("Buscando Macs…")
                if !hasRows { remoteButton }
            }
            .padding()
        case .ready:
            statusView(
                "Aún no hay Macs visibles",
                systemImage: "magnifyingglass",
                message: "Comprueba que ambos equipos estén en el mismo Wi‑Fi y activa «Misma red» en el menú de Mac D de la Mac."
            ) {
                searchButton("Volver a buscar")
            }
        case .permissionDenied:
            statusView(
                "Activa el permiso de red local",
                systemImage: "lock.shield",
                message: "Activa «Red local» para Mac D en Ajustes y vuelve a la app."
            ) {
                Button("Abrir Ajustes") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        openURL(url)
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        case .unavailable:
            statusView(
                "Búsqueda no disponible",
                systemImage: "wifi.exclamationmark",
                message: "Comprueba tu conexión a la red local e inténtalo de nuevo."
            ) {
                searchButton("Volver a buscar")
            }
        }
    }

    private func macRow(_ mac: DiscoveredMac) -> some View {
        let standing = pairing.standing(of: mac)
        let status = standing.discoveryStatus

        return Button {
            pairing.open(mac)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: mac.name)
                        .foregroundStyle(Color(uiColor: .label))
                    Label {
                        status.title
                    } icon: {
                        Image(systemName: status.symbol)
                    }
                    .font(.subheadline)
                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                }
                .multilineTextAlignment(.leading)
            } icon: {
                Image(systemName: "laptopcomputer")
            }
        }
        .accessibilityLabel(Text(verbatim: mac.name))
        .accessibilityValue(status.title)
        .accessibilityHint(standing.hint)
    }

    private func savedMacRow(_ device: PairedDevice, at address: DirectAddress) -> some View {
        Button {
            pairing.open(DiscoveredMac(address: address, name: device.name))
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: device.name)
                        .foregroundStyle(.primary)
                    Text(verbatim: address.description)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "network")
            }
        }
        .swipeActions(allowsFullSwipe: false) {
            forgetAddressButton(for: device)
        }
        .contextMenu {
            forgetAddressButton(for: device)
        }
    }

    private func forgetAddressButton(for device: PairedDevice) -> some View {
        Button("Olvidar dirección", systemImage: "trash", role: .destructive) {
            Task { failedToForgetAddress = !(await pairing.forgetAddress(of: device)) }
        }
    }

    private var remoteButton: some View {
        Button("Desde otra red", systemImage: "globe") { enteringAddress = true }
            .labelStyle(.titleAndIcon)
    }

    private func searchButton(_ title: LocalizedStringKey) -> some View {
        Button(title, action: discovery.restart)
            .buttonStyle(.borderedProminent)
    }

    private func statusView<Actions: View>(
        _ title: LocalizedStringKey,
        systemImage: String,
        message: LocalizedStringKey,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        ContentUnavailableView {
            Label {
                Text(title)
            } icon: {
                Image(systemName: systemImage)
                    .foregroundStyle(.linearGradient(colors: [.teal, .indigo], startPoint: .topLeading,
                                                     endPoint: .bottomTrailing))
            }
        } description: {
            Text(message)
        } actions: {
            VStack(spacing: 14) {
                actions()
                if !hasRows { remoteButton }
            }
            .controlSize(.large)
        }
    }
}

private struct DirectAddressForm: View {
    let onScan: (DirectPairingCode) -> Void
    let onContinue: (DirectAddress) -> Void
    @State private var scanning = false
    @State private var rejected = false
    @State private var input = ""
    @FocusState private var editing: Bool

    var body: some View {
        Group {
            if scanning {
                QRCodeScannerView(codeRejected: rejected, rejectionMessage: "Usa el QR de «Desde otra red» de la Mac.") { text in
                    guard scanning else { return }
                    guard let code = DirectPairingCode(string: text) else {
                        rejected = true
                        return
                    }
                    scanning = false
                    onScan(code)
                }
                .navigationTitle("Escanear QR")
                .navigationBarBackButtonHidden()
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancelar") { scanning = false }
                    }
                }
            } else {
                instructions
                    .navigationTitle("Desde otra red")
            }
        }
        .navigationBarTitleDisplayMode(.inline)
    }

    private var instructions: some View {
        Form {
            Section {
                step("Conecta los dos equipos", icon: "1.circle.fill",
                     detail: "Activa Tailscale con la misma cuenta en la Mac y el iPhone. Así podrás usar datos móviles u otro Wi‑Fi.")
                Link("Cómo configurar Tailscale", destination: URL(string: "https://tailscale.com/docs/how-to/quickstart")!)
            }

            Section {
                step("Escanea el código de tu Mac", icon: "2.circle.fill",
                     detail: "En el menú de Mac D de tu Mac, elige «Desde otra red». Activa el acceso y pulsa «Mostrar QR».")
                Button {
                    editing = false
                    rejected = false
                    scanning = true
                } label: {
                    Label("Escanear QR", systemImage: "qrcode.viewfinder")
                        .labelStyle(.titleAndIcon)
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } footer: {
                Text("Hazlo antes de salir. Después, elige tu Mac en «Macs guardadas» con la VPN activa.")
            }

            Section {
                DisclosureGroup("Introducir dirección manualmente") {
                    TextField("IP o nombre DNS de la Mac", text: $input)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.continue)
                        .focused($editing)
                        .onSubmit(continueWithAddress)
                    Text("Usa la dirección que muestra la Mac o su nombre en tu VPN privada. El puerto predeterminado es \(String(DirectAddress.defaultPort)).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Continuar", action: continueWithAddress)
                        .disabled(DirectAddress(input) == nil)
                }
            }
        }
    }

    private func step(_ title: LocalizedStringKey, icon: String, detail: LocalizedStringKey) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline)
                Text(detail).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func continueWithAddress() {
        guard let address = DirectAddress(input) else { return }
        editing = false
        onContinue(address)
    }
}

private extension PairingModel.Standing {
    var discoveryStatus: (title: Text, symbol: String) {
        switch self {
        case .unpaired: (Text(verbatim: label), "link")
        // Until a check passes the row reads «Por verificar»; the icon tells checking from unreachable.
        case .checking: (Text(verbatim: label), "hourglass")
        case .unreachable: (Text(verbatim: label), "questionmark.circle")
        case .trusted: (Text(verbatim: label), "checkmark.seal.fill")
        case .mismatch: (Text("Identidad distinta"), "exclamationmark.shield")
        case .revoked: (Text("Emparejamiento revocado"), "xmark.shield")
        }
    }
}

extension ColorScheme {
    /// The app accent, tuned for contrast in each appearance.
    var macDAccent: Color {
        self == .dark
            ? Color(red: 0.57, green: 0.83, blue: 0.93)
            : Color(red: 0.03, green: 0.35, blue: 0.48)
    }
}

struct DiscoveredMac: Identifiable, Equatable {
    // The row key and the address pairing connects to. The name is for display only:
    // trust comes from the TLS identity, never from this endpoint or its name.
    let id: NWEndpoint
    let name: String
    let directAddress: DirectAddress?
    let expectedFingerprint: IdentityFingerprint?

    init?(endpoint: NWEndpoint) {
        guard case .service(let advertisedName, _, _, _) = endpoint else { return nil }
        let displayName = advertisedName
            .components(separatedBy: .controlCharacters.union(.newlines))
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !displayName.isEmpty else { return nil }
        id = endpoint
        name = displayName
        directAddress = nil
        expectedFingerprint = nil
    }

    init(address: DirectAddress, name: String? = nil, expectedFingerprint: IdentityFingerprint? = nil) {
        self.expectedFingerprint = expectedFingerprint
        id = address.endpoint
        self.name = name ?? address.description
        directAddress = address
    }
}

@MainActor
@Observable
private final class MacDiscovery {
    enum Status {
        case idle
        case searching
        case ready([DiscoveredMac])
        case permissionDenied
        case unavailable
    }

    private(set) var status: Status = .idle
    @ObservationIgnored private var browser: NWBrowser?

    var macs: [DiscoveredMac] {
        if case .ready(let macs) = status { macs } else { [] }
    }

    deinit {
        browser?.cancel()
    }

    func restart() {
        cancelBrowser()
        status = .searching
        resume()
    }

    func pause() {
        if case .idle = status { return }
        cancelBrowser()
        status = .searching
    }

    func resume() {
        guard case .searching = status, browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: BonjourService.type, domain: "local."), using: .tcp)
        self.browser = browser

        // Network delivers both callbacks on the same main queue passed to start.
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser else { return }
                self.updateStatus(state, browser: browser)
            }
        }
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            MainActor.assumeIsolated {
                guard let self, let browser, self.browser === browser, case .ready = self.status else { return }
                self.showResults(results)
            }
        }
        browser.start(queue: .main)
    }

    private func updateStatus(_ state: NWBrowser.State, browser: NWBrowser) {
        switch state {
        case .setup:
            status = .searching
        case .ready:
            showResults(browser.browseResults)
        case .waiting(let error):
            status = status(for: error)
        case .failed(let error):
            cancelBrowser()
            status = status(for: error)
        case .cancelled:
            self.browser = nil
            status = .unavailable
        @unknown default:
            cancelBrowser()
            status = .unavailable
        }
    }

    private func showResults(_ results: Set<NWBrowser.Result>) {
        let endpoints = Set(results.map(\.endpoint))
        status = .ready(endpoints.compactMap(DiscoveredMac.init(endpoint:)).sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        })
    }

    private func status(for error: NWError) -> Status {
        if case .dns(let code) = error, code == kDNSServiceErr_PolicyDenied {
            return .permissionDenied
        }
        return .unavailable
    }

    private func cancelBrowser() {
        let oldBrowser = browser
        browser = nil
        oldBrowser?.cancel()
    }
}
