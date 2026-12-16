import MacDPointer
import SwiftUI
import UIKit

/// The remote keyboard of a session.
///
/// An invisible first responder receives everything the iPhone keyboard commits and sends it to the Mac
/// at once. An accessory bar above the keyboard adds the keys iOS lacks: Escape, Tab, the arrows and
/// sticky modifiers for shortcuts. Place it in a `background` with no size.
struct RemoteKeyboardHost: UIViewRepresentable {
    /// True while the keyboard is up. The host sets it to false when the person hides the keyboard.
    @Binding var isActive: Bool
    /// False for a Mac that negotiated an older control kind: the bar then offers only the arrows.
    let supportsShortcuts: Bool
    /// Delivers one event to the Mac, in order, and reports whether it was accepted.
    let send: (RemoteKeyboardEvent) -> Bool

    func makeUIView(context: Context) -> RemoteKeyInputView {
        RemoteKeyInputView()
    }

    func updateUIView(_ view: RemoteKeyInputView, context: Context) {
        view.send = send
        view.onEnd = { isActive = false }
        view.setSupportsShortcuts(supportsShortcuts)
        view.setActive(isActive)
    }

    static func dismantleUIView(_ view: RemoteKeyInputView, coordinator: ()) {
        view.setActive(false)
    }
}

/// A view that takes the first responder role to show the iPhone keyboard, and turns each committed
/// character, delete and return into events for the Mac. It draws nothing and takes no touches.
final class RemoteKeyInputView: UIView, UIKeyInput {
    var send: (RemoteKeyboardEvent) -> Bool = { _ in false }
    /// Called when the person hides the keyboard, or the system takes the first responder away.
    var onEnd: () -> Void = {}

    private var input = RemoteKeyboardInput(supportsShortcuts: false)
    private let accessory = RemoteKeyboardAccessoryView()
    private let feedback = RemoteKeyboardFeedback()
    private var wantsKeyboard = false

    init() {
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessory.onKey = { [weak self] key in self?.press(key) }
        accessory.onToggle = { [weak self] modifier in self?.toggle(modifier) }
        accessory.onHide = { [weak self] in self?.end() }
    }

    required init?(coder: NSCoder) {
        return nil
    }

    // MARK: Showing the keyboard

    override var canBecomeFirstResponder: Bool { true }
    override var inputAccessoryView: UIView? { accessory }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if wantsKeyboard, window != nil, !isFirstResponder { becomeFirstResponder() }
    }

    func setSupportsShortcuts(_ supported: Bool) {
        guard supported != input.supportsShortcuts else { return }
        input = RemoteKeyboardInput(supportsShortcuts: supported)
        accessory.supportsShortcuts = supported
        accessory.latched = []
    }

    func setActive(_ active: Bool) {
        wantsKeyboard = active
        if active {
            if window != nil, !isFirstResponder { becomeFirstResponder() }
        } else {
            if isFirstResponder { resignFirstResponder() }
            releaseModifiers()
        }
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        // Another view took the keyboard, for example an alert. Tell the owner, who is still showing it.
        if resigned, wantsKeyboard {
            wantsKeyboard = false
            releaseModifiers()
            onEnd()
        }
        return resigned
    }

    private func end() {
        wantsKeyboard = false
        if isFirstResponder { resignFirstResponder() }
        releaseModifiers()
        onEnd()
    }

    private func releaseModifiers() {
        input.releaseLatchedModifiers()
        accessory.latched = []
    }

    // MARK: Typing

    // Each trait below stops the system from changing what is typed: the Mac receives exactly the
    // characters the person chose, and applies its own autocorrection.
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no
    var keyboardType: UIKeyboardType = .default
    var keyboardAppearance: UIKeyboardAppearance = .default
    var returnKeyType: UIReturnKeyType = .default
    var enablesReturnKeyAutomatically = false
    var isSecureTextEntry = false

    /// Always true, or the keyboard disables its delete key.
    var hasText: Bool { true }

    func insertText(_ text: String) {
        deliver { input.type(text, send: send) }
    }

    func deleteBackward() {
        deliver { input.press(.delete, send: send) }
    }

    private func press(_ key: RemoteKey) {
        deliver { input.press(key, send: send) }
    }

    private func toggle(_ modifier: RemoteKeyModifiers) {
        input.toggleLatch(of: modifier)
        accessory.latched = input.latchedModifiers
    }

    /// Runs one send. A key the Mac did not take, for example while the connection is busy, is dropped and
    /// the person feels it. The latched modifiers follow what the send consumed.
    private func deliver(_ attempt: () -> Bool) {
        if !attempt() { feedback.refused() }
        accessory.latched = input.latchedModifiers
    }

    // MARK: Hardware keyboard

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = presses
        for press in presses {
            guard let key = press.key, handleHardwareKey(key) else { continue }
            unhandled.remove(press)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesEnded(presses.filter { !isHandledHardwareKey($0.key) }, with: event)
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        super.pressesCancelled(presses.filter { !isHandledHardwareKey($0.key) }, with: event)
    }

    /// Keys that insertText never receives from a hardware keyboard, and command shortcuts, which the
    /// system would otherwise swallow. Everything else keeps its normal path through `insertText`.
    private func handleHardwareKey(_ key: UIKey) -> Bool {
        guard let kind = hardwareKey(key) else { return false }
        deliver {
            switch kind {
            case .key(let remoteKey, let modifiers): input.press(remoteKey, holding: modifiers, send: send)
            case .character(let text, let modifiers): input.type(text, holding: modifiers, send: send)
            }
        }
        return true
    }

    private func isHandledHardwareKey(_ key: UIKey?) -> Bool {
        key.flatMap(hardwareKey) != nil
    }

    private enum HardwareKey {
        case key(RemoteKey, RemoteKeyModifiers)
        case character(String, RemoteKeyModifiers)
    }

    private func hardwareKey(_ key: UIKey) -> HardwareKey? {
        var modifiers: RemoteKeyModifiers = []
        if key.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if key.modifierFlags.contains(.alternate) { modifiers.insert(.option) }
        if key.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if key.modifierFlags.contains(.shift) { modifiers.insert(.shift) }

        let named: RemoteKey? = switch key.keyCode {
        case .keyboardUpArrow: .up
        case .keyboardDownArrow: .down
        case .keyboardLeftArrow: .left
        case .keyboardRightArrow: .right
        case .keyboardEscape: .escape
        case .keyboardDeleteForward: .forwardDelete
        case .keyboardTab: .tab
        default: nil
        }
        if let named { return .key(named, modifiers) }

        // Shift alone, or Option alone, only changes the character that insertText delivers.
        guard !modifiers.isDisjoint(with: [.command, .control]), input.supportsShortcuts else { return nil }
        let characters = key.charactersIgnoringModifiers
        return characters.count == 1 ? .character(characters, modifiers) : nil
    }
}

// MARK: Accessory bar

/// The bar above the keyboard: Escape and Tab, the sticky modifiers, the arrows and a button to hide the
/// keyboard. The hide button stays in place and the rest scrolls when it does not fit.
final class RemoteKeyboardAccessoryView: UIInputView, UIInputViewAudioFeedback, UIScrollViewDelegate {
    var onKey: (RemoteKey) -> Void = { _ in }
    var onToggle: (RemoteKeyModifiers) -> Void = { _ in }
    var onHide: () -> Void = {}

    /// Escape, Tab and the modifiers need a Mac that negotiated shortcuts. Without them only the arrows show.
    var supportsShortcuts = false {
        didSet { if supportsShortcuts != oldValue { rebuildKeys() } }
    }

    /// The modifiers that apply to the next key.
    var latched: RemoteKeyModifiers = [] {
        didSet { if latched != oldValue { showLatched(announcing: oldValue) } }
    }

    /// Holds the scroll view so the fade at its edges stays put while the keys scroll.
    private let scrollContainer = UIView()
    private let edgeFade = CAGradientLayer()
    private let scrollView = KeyScrollView()
    private let stack = UIStackView()
    private let hideButton = AccessoryKeyButton(face: .symbol("keyboard.chevron.compact.down"), label: "Ocultar teclado")
    private var modifierButtons: [(modifier: RemoteKeyModifiers, button: AccessoryKeyButton)] = []
    private let feedback = RemoteKeyboardFeedback()
    private var repeating: Task<Void, Never>?
    private var didRepeat = false

    private static let regularHeight: CGFloat = 52
    private static let compactHeight: CGFloat = 48

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 0, height: Self.regularHeight), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        translatesAutoresizingMaskIntoConstraints = false

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.delaysContentTouches = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        edgeFade.startPoint = CGPoint(x: 0, y: 0.5)
        edgeFade.endPoint = CGPoint(x: 1, y: 0.5)
        scrollContainer.layer.mask = edgeFade
        scrollContainer.translatesAutoresizingMaskIntoConstraints = false
        scrollContainer.addSubview(scrollView)

        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 6
        stack.isLayoutMarginsRelativeArrangement = true
        stack.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        stack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)

        let separator = UIView()
        separator.backgroundColor = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false

        hideButton.addAction(UIAction { [weak self] _ in self?.hide() }, for: .touchUpInside)
        hideButton.translatesAutoresizingMaskIntoConstraints = false

        addSubview(scrollContainer)
        addSubview(separator)
        addSubview(hideButton)

        NSLayoutConstraint.activate([
            scrollContainer.topAnchor.constraint(equalTo: topAnchor),
            scrollContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollContainer.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
            scrollContainer.trailingAnchor.constraint(equalTo: separator.leadingAnchor, constant: -2),

            scrollView.topAnchor.constraint(equalTo: scrollContainer.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: scrollContainer.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: scrollContainer.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: scrollContainer.trailingAnchor),

            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),

            separator.widthAnchor.constraint(equalToConstant: 0.5),
            separator.heightAnchor.constraint(equalToConstant: 28),
            separator.centerYAnchor.constraint(equalTo: centerYAnchor),
            separator.trailingAnchor.constraint(equalTo: hideButton.leadingAnchor, constant: -4),

            hideButton.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            hideButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            hideButton.widthAnchor.constraint(equalToConstant: 44),
            hideButton.heightAnchor.constraint(equalToConstant: 44),
        ])

        registerForTraitChanges([UITraitVerticalSizeClass.self]) { (view: Self, _) in
            view.invalidateIntrinsicContentSize()
        }
        rebuildKeys()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateEdgeFade()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateEdgeFade()
    }

    /// Fades the side that has more keys beyond it, so a bar that scrolls shows that it does.
    private func updateEdgeFade() {
        let width = scrollContainer.bounds.width
        guard width > 0 else { return }
        let offset = scrollView.contentOffset.x
        let hasKeysBefore = offset > 1
        let hasKeysAfter = offset + scrollView.bounds.width < scrollView.contentSize.width - 1
        let fade = Double(min(14, width / 4) / width)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        edgeFade.frame = scrollContainer.bounds
        edgeFade.colors = [
            (hasKeysBefore ? UIColor.clear : UIColor.black).cgColor, UIColor.black.cgColor,
            UIColor.black.cgColor, (hasKeysAfter ? UIColor.clear : UIColor.black).cgColor,
        ]
        edgeFade.locations = [0, NSNumber(value: hasKeysBefore ? fade : 0.0001), NSNumber(value: 1 - (hasKeysAfter ? fade : 0.0001)), 1]
        CATransaction.commit()
    }

    override var intrinsicContentSize: CGSize {
        let height = traitCollection.verticalSizeClass == .compact ? Self.compactHeight : Self.regularHeight
        return CGSize(width: UIView.noIntrinsicMetric, height: height)
    }

    /// The keyboard click sounds, when the person turned them on in Settings.
    var enableInputClicksWhenVisible: Bool { true }

    // MARK: Keys

    private func rebuildKeys() {
        stopRepeating()
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        modifierButtons = []

        if supportsShortcuts {
            addKey(.key(.escape), face: .text("esc"), label: "Escape")
            addKey(.key(.tab), face: .text("tab"), label: "Tabulador")
            stack.setCustomSpacing(12, after: stack.arrangedSubviews.last ?? UIView())
            addKey(.modifier(.command), face: .text("⌘"), label: "Comando")
            addKey(.modifier(.option), face: .text("⌥"), label: "Opción")
            addKey(.modifier(.control), face: .text("⌃"), label: "Control")
            addKey(.modifier(.shift), face: .text("⇧"), label: "Mayúsculas")
            stack.setCustomSpacing(12, after: stack.arrangedSubviews.last ?? UIView())
        }
        addKey(.key(.left), face: .symbol("arrow.left"), label: "Flecha izquierda")
        addKey(.key(.up), face: .symbol("arrow.up"), label: "Flecha arriba")
        addKey(.key(.down), face: .symbol("arrow.down"), label: "Flecha abajo")
        addKey(.key(.right), face: .symbol("arrow.right"), label: "Flecha derecha")

        accessibilityElements = stack.arrangedSubviews + [hideButton]
        showLatched(announcing: latched)
    }

    private enum Action {
        case key(RemoteKey)
        case modifier(RemoteKeyModifiers)
    }

    private func addKey(_ action: Action, face: AccessoryKeyButton.Face, label: String) {
        let button = AccessoryKeyButton(face: face, label: label)
        switch action {
        case .key(let key):
            button.addAction(UIAction { [weak self] _ in self?.keyPressStarted(key) }, for: .touchDown)
            button.addAction(UIAction { [weak self] _ in self?.keyPressEnded(key, completed: true) }, for: .touchUpInside)
            button.addAction(
                UIAction { [weak self] _ in self?.keyPressEnded(key, completed: false) },
                for: [.touchUpOutside, .touchCancel]
            )
        case .modifier(let modifier):
            button.accessibilityHint = "Se aplica a la siguiente tecla."
            button.addAction(UIAction { [weak self] _ in self?.modifierTapped(modifier) }, for: .touchUpInside)
            modifierButtons.append((modifier, button))
        }
        stack.addArrangedSubview(button)
    }

    private func keyPressStarted(_ key: RemoteKey) {
        feedback.prepare()
        stopRepeating()
        // Holding an arrow repeats it, like a key. A modifier on the bar makes it a single shortcut.
        guard key.isArrow, latched.isEmpty else { return }
        repeating = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
            while !Task.isCancelled, let self {
                self.didRepeat = true
                self.fire(key)
                do { try await Task.sleep(for: .milliseconds(65)) } catch { return }
            }
        }
    }

    private func keyPressEnded(_ key: RemoteKey, completed: Bool) {
        let repeated = didRepeat
        stopRepeating()
        if completed, !repeated { fire(key) }
    }

    private func stopRepeating() {
        repeating?.cancel()
        repeating = nil
        didRepeat = false
    }

    private func fire(_ key: RemoteKey) {
        feedback.keyPressed()
        onKey(key)
    }

    private func modifierTapped(_ modifier: RemoteKeyModifiers) {
        feedback.modifierToggled()
        onToggle(modifier)
    }

    private func hide() {
        stopRepeating()
        feedback.keyPressed()
        onHide()
    }

    private func showLatched(announcing previous: RemoteKeyModifiers) {
        for (modifier, button) in modifierButtons {
            let isLatched = latched.contains(modifier)
            button.isLatched = isLatched
            button.accessibilityValue = isLatched ? "Activado" : "Desactivado"
            if isLatched != previous.contains(modifier), UIAccessibility.isVoiceOverRunning {
                UIAccessibility.post(
                    notification: .announcement,
                    argument: "\(button.accessibilityLabel ?? "") \(isLatched ? "activado" : "desactivado")"
                )
            }
        }
    }
}

/// Lets a drag that starts on a key scroll the bar, instead of being swallowed by the button.
private final class KeyScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }
}

/// One key of the bar: at least 44 points square, with the look of a key of the system keyboard.
private final class AccessoryKeyButton: UIButton {
    enum Face {
        case text(String)
        case symbol(String)
    }

    var isLatched = false {
        didSet { if isLatched != oldValue { updateAppearance() } }
    }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { updateAppearance() } }
    }

    private let isModifierGlyph: Bool

    init(face: Face, label: String) {
        switch face {
        case .text(let title): isModifierGlyph = title.count == 1
        case .symbol: isModifierGlyph = false
        }
        super.init(frame: .zero)

        layer.cornerRadius = 8
        layer.cornerCurve = .continuous
        layer.shadowOffset = CGSize(width: 0, height: 1)
        layer.shadowOpacity = 1
        layer.shadowRadius = 0
        titleLabel?.adjustsFontForContentSizeCategory = true
        accessibilityLabel = label

        switch face {
        case .text(let title):
            let size: CGFloat = isModifierGlyph ? 22 : 15
            let font = UIFont.systemFont(ofSize: size, weight: isModifierGlyph ? .regular : .medium)
            titleLabel?.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: font, maximumPointSize: size + 6)
            setTitle(title, for: .normal)
        case .symbol(let name):
            let configuration = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            setImage(UIImage(systemName: name, withConfiguration: configuration), for: .normal)
        }

        NSLayoutConstraint.activate([
            widthAnchor.constraint(greaterThanOrEqualToConstant: 44),
            heightAnchor.constraint(equalToConstant: 44),
        ])
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: Self, _) in view.updateAppearance() }
        updateAppearance()
    }

    required init?(coder: NSCoder) {
        return nil
    }

    private func updateAppearance() {
        backgroundColor = isLatched ? KeyPalette.accent : (isHighlighted ? KeyPalette.pressed : KeyPalette.key)
        let foreground = isLatched ? KeyPalette.onAccent : UIColor.label
        setTitleColor(foreground, for: .normal)
        tintColor = foreground
        layer.shadowColor = KeyPalette.shadow.resolvedColor(with: traitCollection).cgColor
    }
}

private enum KeyPalette {
    static let accent = UIColor {
        $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.57, green: 0.83, blue: 0.93, alpha: 1)
            : UIColor(red: 0.03, green: 0.35, blue: 0.48, alpha: 1)
    }
    static let onAccent = UIColor { $0.userInterfaceStyle == .dark ? .black : .white }
    static let key = UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.24) : UIColor(white: 1, alpha: 0.95)
    }
    static let pressed = UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.42) : UIColor(white: 0.72, alpha: 1)
    }
    static let shadow = UIColor {
        $0.userInterfaceStyle == .dark ? UIColor(white: 0, alpha: 0) : UIColor(white: 0, alpha: 0.28)
    }
}

/// Haptics for the keys the bar adds. The system keyboard makes its own for the keys it draws.
@MainActor
private final class RemoteKeyboardFeedback {
    private let impact = UIImpactFeedbackGenerator(style: .light)
    private let selection = UISelectionFeedbackGenerator()
    private let notification = UINotificationFeedbackGenerator()
    private var lastRefusal = ContinuousClock.now - .seconds(1)

    func prepare() {
        impact.prepare()
    }

    func keyPressed() {
        impact.impactOccurred()
        UIDevice.current.playInputClick()
    }

    func modifierToggled() {
        selection.selectionChanged()
        UIDevice.current.playInputClick()
    }

    /// A key held down can be refused many times a second. The person only needs to feel it once.
    func refused() {
        let now = ContinuousClock.now
        guard now - lastRefusal > .milliseconds(400) else { return }
        lastRefusal = now
        notification.notificationOccurred(.warning)
    }
}

#if DEBUG
/// `--keyboard-demo-for-testing`: the session keyboard over a stand-in for the Mac screen, with a log of
/// what it would send. `--keyboard-demo-legacy` offers it as a Mac without shortcuts would, and
/// `--keyboard-demo-sheet` shows it in a full-screen sheet, as the real session is shown.
struct RemoteKeyboardDemo: View {
    @State private var presentsSheet = true
    private let usesSheet = ProcessInfo.processInfo.arguments.contains("--keyboard-demo-sheet")

    var body: some View {
        if usesSheet {
            Color(uiColor: .systemGroupedBackground)
                .ignoresSafeArea()
                .sheet(isPresented: $presentsSheet) {
                    ZStack { NavigationStack { RemoteKeyboardDemoSession() } }
                        .presentationDragIndicator(.hidden)
                        .presentationCompactAdaptation(horizontal: .automatic, vertical: .fullScreenCover)
                        .interactiveDismissDisabled()
                }
        } else {
            RemoteKeyboardDemoSession()
        }
    }
}

private struct RemoteKeyboardDemoSession: View {
    @State private var showsKeyboard = false
    @State private var log: [String] = []
    private let supportsShortcuts = !ProcessInfo.processInfo.arguments.contains("--keyboard-demo-legacy")

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(log.enumerated()), id: \.offset) { index, line in
                            Text(verbatim: line)
                                .font(.system(.footnote, design: .monospaced))
                                .id(index)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .onChange(of: log.count) { proxy.scrollTo(log.count - 1) }
            }
            .background(Color(red: 0.06, green: 0.12, blue: 0.2))
            .foregroundStyle(.white)
            .clipShape(.rect(cornerRadius: 12))
            .padding(12)

            if !showsKeyboard {
                Button("Abrir teclado", systemImage: "keyboard") { showsKeyboard = true }
                    .buttonStyle(.borderedProminent)
                    .padding(.bottom, 12)
            }
        }
        .background {
            RemoteKeyboardHost(isActive: $showsKeyboard, supportsShortcuts: supportsShortcuts) { event in
                log.append(Self.describe(event))
                return true
            }
            .frame(width: 0, height: 0)
        }
    }

    private static func describe(_ event: RemoteKeyboardEvent) -> String {
        switch event {
        case .text(let text): "texto «\(text)»"
        case .key(let key): "tecla \(name(of: key))"
        case .shortcut(let modifiers, let key): "atajo \(symbols(of: modifiers))\(name(of: key))"
        }
    }

    private static func symbols(of modifiers: RemoteKeyModifiers) -> String {
        [(RemoteKeyModifiers.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
            .filter { modifiers.contains($0.0) }.map(\.1).joined()
    }

    private static func name(of key: RemoteShortcutKey) -> String {
        switch key {
        case .named(let key): name(of: key)
        case .character(let scalar): String(scalar).uppercased()
        }
    }

    private static func name(of key: RemoteKey) -> String {
        switch key {
        case .return: "⏎"
        case .delete: "⌫"
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .tab: "⇥"
        case .escape: "⎋"
        case .forwardDelete: "⌦"
        case .space: "␣"
        }
    }
}
#endif
