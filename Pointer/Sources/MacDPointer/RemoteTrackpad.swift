/// Local input events from the touch surface.
public enum TrackpadEvent: Equatable, Sendable {
    /// Incremental movement in points, with positive y pointing down.
    case move(dx: Double, dy: Double)
    case click
    case doubleClick
}

/// Pointer acceleration like a Mac trackpad: slow movement stays precise and a quick flick crosses
/// the screen. The iPhone's surface is much smaller than the Mac's screen, so even slow movement gains a little.
public struct TrackpadAcceleration {
    static let slowGain = 1.5
    static let fastGain = 4.0
    /// Speeds in points per second where the gain starts and stops rising.
    static let slowSpeed = 100.0
    static let fastSpeed = 1_100.0

    private var smoothedSpeed = 0.0
    private var lastTime: Double?

    public init() {}

    public static func gain(forSpeed speed: Double) -> Double {
        let progress = min(1, max(0, (speed - slowSpeed) / (fastSpeed - slowSpeed)))
        // Ease in so medium speeds keep most of their precision.
        return slowGain + (fastGain - slowGain) * progress * progress
    }

    /// Scales one movement sample taken at `time` seconds.
    public mutating func apply(dx: Double, dy: Double, at time: Double) -> (dx: Double, dy: Double) {
        let distance = (dx * dx + dy * dy).squareRoot()
        if let lastTime, time > lastTime {
            let speed = distance / max(time - lastTime, 1.0 / 240)
            smoothedSpeed = smoothedSpeed * 0.5 + speed * 0.5
        }
        lastTime = time
        let gain = Self.gain(forSpeed: smoothedSpeed)
        return (dx * gain, dy * gain)
    }

    public mutating func reset() {
        smoothedSpeed = 0
        lastTime = nil
    }
}

#if os(iOS)
import SwiftUI
import UIKit

/// Two-finger gestures that magnify the iPhone's view of the Mac. They never reach the Mac.
public enum TrackpadZoomEvent: Sendable {
    /// Multiply the magnification by `scale` around a point in window coordinates.
    case pinch(scale: Double, location: CGPoint)
    /// Move the magnified view by a translation in points.
    case pan(dx: Double, dy: Double)
    /// The fingers lifted.
    case ended
}

public struct RemoteTrackpad: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEnabled) private var isEnabled
    private let showsInstructions: Bool
    private let onZoom: ((TrackpadZoomEvent) -> Void)?
    private let onAppWindows: (() -> Void)?
    private let onEvent: (TrackpadEvent) -> Void

    public init(
        showsInstructions: Bool = true,
        onZoom: ((TrackpadZoomEvent) -> Void)? = nil,
        onAppWindows: (() -> Void)? = nil,
        onEvent: @escaping (TrackpadEvent) -> Void
    ) {
        self.showsInstructions = showsInstructions
        self.onZoom = onZoom
        self.onAppWindows = onAppWindows
        self.onEvent = onEvent
    }

    @ViewBuilder
    public var body: some View {
        if showsInstructions {
            instructions.overlay { input }
        } else {
            input
        }
    }

    private var input: some View {
        TrackpadInput(onZoom: onZoom, onAppWindows: onAppWindows, onEvent: onEvent)
    }

    private var instructions: some View {
        let surface = RoundedRectangle(cornerRadius: 24)

        return VStack(spacing: 6) {
            Label("Trackpad", systemImage: "cursorarrow")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary)

            Text(onZoom == nil ? "Desliza para mover. Toca para hacer clic."
                               : "Desliza para mover. Toca para hacer clic. Pellizca para hacer zoom.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if onAppWindows != nil {
                Text("Desliza tres dedos hacia abajo para ver las ventanas de la app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityHidden(true)
        .padding(16)
        .frame(maxWidth: .infinity, minHeight: 132)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: surface)
        .overlay {
            surface.strokeBorder(Color(uiColor: .separator), lineWidth: 1 / displayScale)
        }
    }
}

private struct TrackpadInput: UIViewRepresentable {
    let onZoom: ((TrackpadZoomEvent) -> Void)?
    let onAppWindows: (() -> Void)?
    let onEvent: (TrackpadEvent) -> Void

    func makeUIView(context: Context) -> TrackpadInputView {
        let view = TrackpadInputView(onEvent: onEvent)
        view.onZoom = onZoom
        view.onAppWindows = onAppWindows
        view.setInputEnabled(context.environment.isEnabled)
        return view
    }

    func updateUIView(_ uiView: TrackpadInputView, context: Context) {
        uiView.setInputEnabled(context.environment.isEnabled)
        uiView.onEvent = onEvent
        uiView.onZoom = onZoom
        uiView.onAppWindows = onAppWindows
    }
}

private final class TrackpadInputView: UIView, UIGestureRecognizerDelegate {
    var onEvent: (TrackpadEvent) -> Void
    var onZoom: ((TrackpadZoomEvent) -> Void)?
    var onAppWindows: (() -> Void)?
    private var acceleration = TrackpadAcceleration()
    private let clickFeedback = UIImpactFeedbackGenerator(style: .light)
    private var zoomPinch: UIPinchGestureRecognizer?
    private var zoomPan: UIPanGestureRecognizer?

    init(onEvent: @escaping (TrackpadEvent) -> Void) {
        self.onEvent = onEvent
        super.init(frame: .zero)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(panDidChange(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1

        // Each tap clicks at once. Two quick taps reach the Mac as two quick clicks, which the Mac
        // turns into a double click, so no tap waits to rule out a second one.
        let tap = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
        tap.require(toFail: pan)
        addGestureRecognizer(pan)
        addGestureRecognizer(tap)

        let appWindows = UISwipeGestureRecognizer(target: self, action: #selector(showAppWindows))
        appWindows.direction = .down
        appWindows.numberOfTouchesRequired = 3
        addGestureRecognizer(appWindows)

        // Two fingers magnify the local view. They pinch and pan together, like in Photos.
        let zoomPinch = UIPinchGestureRecognizer(target: self, action: #selector(zoomPinchDidChange(_:)))
        let zoomPan = UIPanGestureRecognizer(target: self, action: #selector(zoomPanDidChange(_:)))
        zoomPan.minimumNumberOfTouches = 2
        zoomPan.maximumNumberOfTouches = 2
        zoomPinch.delegate = self
        zoomPan.delegate = self
        addGestureRecognizer(zoomPinch)
        addGestureRecognizer(zoomPan)
        self.zoomPinch = zoomPinch
        self.zoomPan = zoomPan

        isAccessibilityElement = true
        accessibilityLabel = "Trackpad"
        accessibilityTraits = .button
        accessibilityHint = "Usa Acciones para mover el puntero o hacer doble clic."
        accessibilityCustomActions = [
            action("Doble clic", event: .doubleClick),
            action("Mover a la izquierda", event: .move(dx: -16, dy: 0)),
            action("Mover a la derecha", event: .move(dx: 16, dy: 0)),
            action("Mover hacia arriba", event: .move(dx: 0, dy: -16)),
            action("Mover hacia abajo", event: .move(dx: 0, dy: 16))
        ]
    }

    required init?(coder: NSCoder) {
        return nil
    }

    func setInputEnabled(_ enabled: Bool) {
        guard isUserInteractionEnabled != enabled else { return }
        isUserInteractionEnabled = enabled
        accessibilityTraits = enabled ? .button : [.button, .notEnabled]
        for recognizer in gestureRecognizers ?? [] {
            recognizer.isEnabled = enabled
        }
    }

    override func accessibilityActivate() -> Bool {
        guard isUserInteractionEnabled else { return false }
        onEvent(.click)
        return true
    }

    private func action(_ title: String, event: TrackpadEvent) -> UIAccessibilityCustomAction {
        UIAccessibilityCustomAction(name: title) { [weak self] _ in
            guard let self, self.isUserInteractionEnabled else { return false }
            self.onEvent(event)
            return true
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        // Zoom may start while one finger is already moving the pointer; `panDidChange` then stops.
        let zoom: [UIGestureRecognizer?] = [zoomPinch, zoomPan]
        return zoom.contains { $0 === gestureRecognizer } || zoom.contains { $0 === other }
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer is UISwipeGestureRecognizer { return onAppWindows != nil }
        if gestureRecognizer === zoomPinch || gestureRecognizer === zoomPan { return onZoom != nil }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    @objc private func showAppWindows() {
        guard isUserInteractionEnabled else { return }
        onAppWindows?()
    }

    private var isZooming: Bool {
        [zoomPinch, zoomPan].contains { recognizer in
            guard let recognizer else { return false }
            return recognizer.state == .began || recognizer.state == .changed
        }
    }

    @objc private func zoomPinchDidChange(_ recognizer: UIPinchGestureRecognizer) {
        guard isUserInteractionEnabled, let onZoom else { return }
        switch recognizer.state {
        case .began, .changed:
            let scale = Double(recognizer.scale)
            recognizer.scale = 1
            guard recognizer.numberOfTouches == 2, scale.isFinite, scale > 0 else { return }
            onZoom(.pinch(scale: scale, location: recognizer.location(in: nil)))
        case .ended, .cancelled, .failed:
            onZoom(.ended)
        default:
            break
        }
    }

    @objc private func zoomPanDidChange(_ recognizer: UIPanGestureRecognizer) {
        guard isUserInteractionEnabled, let onZoom else { return }
        switch recognizer.state {
        case .began, .changed:
            let change = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            guard change.x.isFinite, change.y.isFinite, change != .zero else { return }
            onZoom(.pan(dx: Double(change.x), dy: Double(change.y)))
        default:
            break
        }
    }

    @objc private func panDidChange(_ recognizer: UIPanGestureRecognizer) {
        // A second finger zooms. It must not move the Mac's pointer.
        guard isUserInteractionEnabled, recognizer.numberOfTouches <= 1, !isZooming else { return }
        switch recognizer.state {
        case .began, .changed, .ended:
            if recognizer.state == .began { acceleration.reset() }
            let change = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            guard change.x.isFinite, change.y.isFinite, change != .zero else { return }
            let move = acceleration.apply(dx: Double(change.x), dy: Double(change.y), at: CACurrentMediaTime())
            onEvent(.move(dx: move.dx, dy: move.dy))
        default:
            break
        }
    }

    @objc private func didTap(_ recognizer: UITapGestureRecognizer) {
        guard isUserInteractionEnabled else { return }
        clickFeedback.impactOccurred()
        onEvent(.click)
    }
}
#endif
