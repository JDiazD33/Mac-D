import CoreGraphics
import Testing
@testable import MacDVideo

struct VideoPresentationGeometryTests {
    @Test(arguments: [CGSize(width: 400, height: 800), CGSize(width: 800, height: 400)])
    func normalizesTouchesInTheFittedImage(_ viewportSize: CGSize) throws {
        let bounds = CGRect(origin: CGPoint(x: 15, y: 30), size: viewportSize)
        let video = VideoPresentationGeometry.fit(CGSize(width: 1920, height: 1080), in: bounds)
        #expect(VideoPresentationGeometry.normalizedLocation(video.origin, in: video) == .zero)
        #expect(VideoPresentationGeometry.normalizedLocation(CGPoint(x: video.midX, y: video.midY), in: video)
                == CGPoint(x: 0.5, y: 0.5))

        let nearBottomRight = CGPoint(x: video.minX + video.width * 0.75, y: video.minY + video.height * 0.875)
        let normalized = try #require(VideoPresentationGeometry.normalizedLocation(nearBottomRight, in: video))
        #expect(abs(normalized.x - 0.75) < 1e-12)
        #expect(abs(normalized.y - 0.875) < 1e-12)
    }

    @Test func letterboxMarginsAreOutsideTheImage() {
        let video = VideoPresentationGeometry.fit(CGSize(width: 1600, height: 900),
                                                 in: CGRect(x: 0, y: 0, width: 400, height: 800))
        #expect(VideoPresentationGeometry.normalizedLocation(CGPoint(x: 200, y: 100), in: video) == nil)
        #expect(VideoPresentationGeometry.normalizedLocation(CGPoint(x: 200, y: 700), in: video) == nil)
        #expect(VideoPresentationGeometry.normalizedLocation(CGPoint(x: CGFloat.nan, y: video.midY), in: video) == nil)
    }

    @Test func pillarboxMarginsAreOutsideTheImage() {
        let video = VideoPresentationGeometry.fit(CGSize(width: 1600, height: 900),
                                                 in: CGRect(x: 0, y: 0, width: 1000, height: 400))
        #expect(VideoPresentationGeometry.normalizedLocation(CGPoint(x: 50, y: 200), in: video) == nil)
        #expect(VideoPresentationGeometry.normalizedLocation(CGPoint(x: 950, y: 200), in: video) == nil)
    }
}
