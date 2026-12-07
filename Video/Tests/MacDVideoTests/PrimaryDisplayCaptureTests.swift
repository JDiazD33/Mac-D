#if os(macOS)
@testable import MacDVideo
import Testing

@Suite
struct PrimaryDisplayCaptureTests {
    @Test func boundsHDAndPreservesDisplayAspectRatio() throws {
        let widescreen = try #require(PrimaryDisplayCapture.outputSize(width: 3_840, height: 2_160))
        #expect(widescreen.width == 1_920)
        #expect(widescreen.height == 1_080)

        let portrait = try #require(PrimaryDisplayCapture.outputSize(width: 1_080, height: 1_920))
        #expect(portrait.width == 606)
        #expect(portrait.height == 1_080)
    }

    @Test func roundsDownToEvenDimensionsWithoutUpscaling() throws {
        let small = try #require(PrimaryDisplayCapture.outputSize(width: 801, height: 601))
        #expect(small.width == 800)
        #expect(small.height == 600)
        #expect(PrimaryDisplayCapture.outputSize(width: 0, height: 600) == nil)
        #expect(PrimaryDisplayCapture.outputSize(width: 800, height: 1) == nil)
    }

    @Test @MainActor
    func invalidFrameRateDoesNotReachSystemCapture() async {
        let capture = PrimaryDisplayCapture()
        await capture.stop()
        await #expect(throws: H264EncoderError.invalidConfiguration) {
            try await capture.start(framesPerSecond: 0, onFrame: { _ in }, onFailure: { _ in })
        }
        await capture.stop()
        await #expect(throws: H264EncoderError.invalidConfiguration) {
            try await capture.start(framesPerSecond: 0, onFrame: { _ in }, onFailure: { _ in })
        }
    }
}
#endif
