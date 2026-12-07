import SwiftUI

/// Draws the confirmed cursor over an aspect-fit video surface.
public struct PointerOverlay: View {
    private let position: PointerPosition?
    private let videoSize: CGSize

    public init(position: PointerPosition?, videoSize: CGSize) {
        self.position = position
        self.videoSize = videoSize
    }

    public var body: some View {
        Canvas { context, size in
            guard let position,
                  let viewport = PointerViewport(
                      videoSize: videoSize,
                      availableRect: CGRect(origin: .zero, size: size)
                  ) else {
                return
            }

            context.clip(to: Path(viewport.videoRect))
            let center = viewport.location(of: position)
            let halo = circle(centeredAt: center, radius: 13)
            context.fill(halo, with: .color(.white.opacity(0.30)))
            context.stroke(halo, with: .color(.black.opacity(0.80)), lineWidth: 3)
            context.stroke(halo, with: .color(.white.opacity(0.95)), lineWidth: 1)
            context.fill(circle(centeredAt: center, radius: 3.5), with: .color(.black.opacity(0.85)))
            context.fill(circle(centeredAt: center, radius: 2), with: .color(.white))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func circle(centeredAt center: CGPoint, radius: CGFloat) -> Path {
        Path(ellipseIn: CGRect(
            x: center.x - radius,
            y: center.y - radius,
            width: radius * 2,
            height: radius * 2
        ))
    }
}
