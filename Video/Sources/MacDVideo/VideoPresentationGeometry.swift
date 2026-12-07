import CoreGraphics

enum VideoPresentationGeometry {
    static func fit(_ videoSize: CGSize, in bounds: CGRect) -> CGRect {
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let width = videoSize.width * scale
        let height = videoSize.height * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    static func normalizedLocation(_ point: CGPoint, in videoRect: CGRect) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite,
              !videoRect.isEmpty, !videoRect.isInfinite, videoRect.contains(point) else { return nil }
        return CGPoint(x: (point.x - videoRect.minX) / videoRect.width,
                       y: (point.y - videoRect.minY) / videoRect.height)
    }
}
