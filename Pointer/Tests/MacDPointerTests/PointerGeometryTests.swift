import CoreGraphics
@testable import MacDPointer
import Testing

@Test func normalizedCoordinatesRejectInvalidValues() {
    for value in [-Double.infinity, -0.01, 1.01, Double.infinity, Double.nan] {
        #expect(PointerPosition(x: value, y: 0.5) == nil)
        #expect(PointerPosition(x: 0.5, y: value) == nil)
    }
}

@Test func landscapeVideoFitsPortraitViewport() throws {
    let viewport = try #require(PointerViewport(
        videoSize: CGSize(width: 1920, height: 1080),
        availableRect: CGRect(x: 0, y: 0, width: 320, height: 500)
    ))
    let center = try #require(PointerPosition(x: 0.5, y: 0.5))

    #expect(viewport.videoRect == CGRect(x: 0, y: 160, width: 320, height: 180))
    #expect(viewport.location(of: center) == CGPoint(x: 160, y: 250))
}

@Test func pointerMapsToVideoCornersWithinAnOffsetViewport() throws {
    let viewport = try #require(PointerViewport(
        videoSize: CGSize(width: 100, height: 200),
        availableRect: CGRect(x: -25, y: 10, width: 360, height: 200)
    ))
    let topLeft = try #require(PointerPosition(x: 0, y: 0))
    let topRight = try #require(PointerPosition(x: 1, y: 0))
    let bottomLeft = try #require(PointerPosition(x: 0, y: 1))
    let bottomRight = try #require(PointerPosition(x: 1, y: 1))

    #expect(viewport.videoRect == CGRect(x: 105, y: 10, width: 100, height: 200))
    #expect(viewport.location(of: topLeft) == CGPoint(x: 105, y: 10))
    #expect(viewport.location(of: topRight) == CGPoint(x: 205, y: 10))
    #expect(viewport.location(of: bottomLeft) == CGPoint(x: 105, y: 210))
    #expect(viewport.location(of: bottomRight) == CGPoint(x: 205, y: 210))
}

@Test func matchingAspectRatiosFillAvailableBounds() throws {
    let bounds = CGRect(x: 20, y: 25, width: 420, height: 210)
    let viewport = try #require(PointerViewport(
        videoSize: CGSize(width: 840, height: 420),
        availableRect: bounds
    ))

    #expect(viewport.videoRect == bounds)
}

@Test func viewportRejectsInvalidVideoAndBounds() {
    let videoSize = CGSize(width: 1920, height: 1080)
    let bounds = CGRect(x: 0, y: 0, width: 320, height: 500)

    for size in [
        CGSize.zero,
        CGSize(width: 1920, height: -1),
        CGSize(width: CGFloat.nan, height: 1080),
        CGSize(width: 1920, height: CGFloat.infinity),
    ] {
        #expect(PointerViewport(videoSize: size, availableRect: bounds) == nil)
    }

    for rect in [
        CGRect.null,
        CGRect.infinite,
        CGRect.zero,
        CGRect(x: 0, y: 0, width: -320, height: 500),
        CGRect(x: 0, y: CGFloat.nan, width: 320, height: 500),
        CGRect(x: 0, y: 0, width: 320, height: CGFloat.infinity),
        CGRect(x: CGFloat.greatestFiniteMagnitude, y: 0,
               width: CGFloat.greatestFiniteMagnitude, height: 500),
    ] {
        #expect(PointerViewport(videoSize: videoSize, availableRect: rect) == nil)
    }
}

@Test func trackpadAccelerationKeepsSlowMovementPreciseAndSpeedsUpFlicks() {
    #expect(TrackpadAcceleration.gain(forSpeed: 0) == TrackpadAcceleration.slowGain)
    #expect(TrackpadAcceleration.gain(forSpeed: 50_000) == TrackpadAcceleration.fastGain)
    let medium = TrackpadAcceleration.gain(forSpeed: 500)
    #expect(medium > TrackpadAcceleration.slowGain && medium < TrackpadAcceleration.fastGain)

    var slow = TrackpadAcceleration()
    var fast = TrackpadAcceleration()
    var slowTotal = 0.0
    var fastTotal = 0.0
    // The same 60 points, moved over one second and over a twentieth of a second.
    for step in 0..<12 {
        slowTotal += slow.apply(dx: 5, dy: 0, at: Double(step) / 12).dx
        fastTotal += fast.apply(dx: 5, dy: 0, at: Double(step) / 240).dx
    }
    #expect(slowTotal < 60 * 2)
    #expect(fastTotal > slowTotal * 1.8)
}
