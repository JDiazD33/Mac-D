/// Local input events from the touch surface.
public enum TrackpadEvent: Equatable, Sendable {
    /// Incremental movement in points, with positive y pointing down.
    case move(dx: Double, dy: Double)
    case click
    case doubleClick
}

#if os(iOS)
import SwiftUI
import UIKit

public struct RemoteTrackpad: View {
    @Environment(\.displayScale) private var displayScale
    @Environment(\.isEnabled) private var isEnabled
    private let showsInstructions: Bool
    private let onEvent: (TrackpadEvent) -> Void

    public init(showsInstructions: Bool = true, onEvent: @escaping (TrackpadEvent) -> Void) {
        self.showsInstructions = showsInstructions
        self.onEvent = onEvent
    }

    @ViewBuilder
    public var body: some View {
        if showsInstructions {
            instructions.overlay { TrackpadInput(onEvent: onEvent) }
        } else {
            TrackpadInput(onEvent: onEvent)
        }
    }

    private var instructions: some View {
        let surface = RoundedRectangle(cornerRadius: 24)

        return VStack(spacing: 6) {
            Label("Trackpad", systemImage: "cursorarrow")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isEnabled ? Color.primary : Color.secondary)

            Text("Desliza para mover. Toca para hacer clic.")
                .font(.footnote)
                .foregroundStyle(.secondary)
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
    let onEvent: (TrackpadEvent) -> Void

    func makeUIView(context: Context) -> TrackpadInputView {
        let view = TrackpadInputView(onEvent: onEvent)
        view.setInputEnabled(context.environment.isEnabled)
        return view
    }

    func updateUIView(_ uiView: TrackpadInputView, context: Context) {
        uiView.setInputEnabled(context.environment.isEnabled)
        uiView.onEvent = onEvent
    }
}

private final class TrackpadInputView: UIView {
    var onEvent: (TrackpadEvent) -> Void

    init(onEvent: @escaping (TrackpadEvent) -> Void) {
        self.onEvent = onEvent
        super.init(frame: .zero)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(panDidChange(_:)))
        pan.minimumNumberOfTouches = 1
        pan.maximumNumberOfTouches = 1

        let tap = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(didTap(_:)))
        doubleTap.numberOfTapsRequired = 2

        // Let motion win over taps and emit just one event for a double tap.
        doubleTap.require(toFail: pan)
        tap.require(toFail: pan)
        tap.require(toFail: doubleTap)
        addGestureRecognizer(pan)
        addGestureRecognizer(tap)
        addGestureRecognizer(doubleTap)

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

    @objc private func panDidChange(_ recognizer: UIPanGestureRecognizer) {
        guard isUserInteractionEnabled else { return }
        switch recognizer.state {
        case .began, .changed, .ended:
            let change = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            guard change.x.isFinite, change.y.isFinite, change != .zero else { return }
            onEvent(.move(dx: Double(change.x), dy: Double(change.y)))
        default:
            break
        }
    }

    @objc private func didTap(_ recognizer: UITapGestureRecognizer) {
        guard isUserInteractionEnabled else { return }
        onEvent(recognizer.numberOfTapsRequired == 2 ? .doubleClick : .click)
    }
}
#endif
