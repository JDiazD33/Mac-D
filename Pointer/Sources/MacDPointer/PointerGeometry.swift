import CoreGraphics

/// A point in the captured display, normalized from its top-left corner.
public struct PointerPosition: Equatable, Sendable {
    public let x: Double
    public let y: Double

    public init?(x: Double, y: Double) {
        guard (0...1).contains(x), (0...1).contains(y) else { return nil }
        self.x = x
        self.y = y
    }
}

/// The portion of a viewport occupied by an aspect-fit video frame.
public struct PointerViewport {
    public let videoRect: CGRect

    public init?(videoSize: CGSize, availableRect: CGRect) {
        let width = availableRect.size.width
        let height = availableRect.size.height
        guard videoSize.width.isFinite, videoSize.height.isFinite,
              videoSize.width > 0, videoSize.height > 0,
              width.isFinite, height.isFinite, width > 0, height > 0,
              !availableRect.isInfinite,
              availableRect.minX.isFinite, availableRect.minY.isFinite,
              availableRect.maxX.isFinite, availableRect.maxY.isFinite
        else { return nil }

        let videoAspect = videoSize.width / videoSize.height
        let fittedWidth: CGFloat
        let fittedHeight: CGFloat
        if videoAspect > width / height {
            fittedWidth = width
            fittedHeight = width / videoAspect
        } else {
            fittedWidth = height * videoAspect
            fittedHeight = height
        }

        guard fittedWidth.isFinite, fittedHeight.isFinite,
              fittedWidth > 0, fittedHeight > 0
        else { return nil }

        videoRect = CGRect(
            x: availableRect.minX + (width - fittedWidth) / 2,
            y: availableRect.minY + (height - fittedHeight) / 2,
            width: fittedWidth,
            height: fittedHeight
        )
    }

    public func location(of position: PointerPosition) -> CGPoint {
        CGPoint(
            x: videoRect.minX + CGFloat(position.x) * videoRect.width,
            y: videoRect.minY + CGFloat(position.y) * videoRect.height
        )
    }
}
