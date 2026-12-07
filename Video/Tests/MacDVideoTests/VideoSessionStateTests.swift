import Foundation
import MacDVideo
import Testing

@Suite
struct VideoSessionStateTests {
    @Test func waitsForPresentationBeforeGoingLiveAndClearsOnDisconnect() {
        let id = UUID()
        var state = VideoSessionState()

        #expect(state.phase == .idle)
        #expect(state.sessionID == nil)

        let began = state.begin(id)
        let duplicateBeginWhileWaiting = state.begin(id)
        #expect(began)
        #expect(!duplicateBeginWhileWaiting)
        #expect(state.phase == .waitingForFirstFrame)
        #expect(state.sessionID == id)

        let presented = state.confirmFirstPresentation(id)
        let duplicatePresentation = state.confirmFirstPresentation(id)
        let duplicateBeginWhileLive = state.begin(id)
        #expect(presented)
        #expect(!duplicatePresentation)
        #expect(!duplicateBeginWhileLive)
        #expect(state.phase == .live)
        #expect(state.sessionID == id)

        let ended = state.end(id, interrupted: false)
        #expect(ended)
        #expect(state == VideoSessionState())
    }

    @Test func ignoresPresentationAndCloseFromAReplacedSession() {
        let oldID = UUID()
        let currentID = UUID()
        var state = VideoSessionState()
        state.begin(oldID)
        state.confirmFirstPresentation(oldID)

        let replaced = state.begin(currentID)
        let stalePresentation = state.confirmFirstPresentation(oldID)
        let staleClose = state.end(oldID, interrupted: true)
        #expect(replaced)
        #expect(!stalePresentation)
        #expect(!staleClose)
        #expect(state.phase == .waitingForFirstFrame)
        #expect(state.sessionID == currentID)

        let presented = state.confirmFirstPresentation(currentID)
        #expect(presented)
        #expect(state.phase == .live)
    }

    @Test func cancellationBeforePresentationKeepsTheSessionIdle() {
        let id = UUID()
        var state = VideoSessionState()
        state.begin(id)

        let cancelled = state.end(id, interrupted: false)
        let latePresentation = state.confirmFirstPresentation(id)
        #expect(cancelled)
        #expect(!latePresentation)
        #expect(state == VideoSessionState())
    }

    @Test(arguments: [false, true])
    func interruptionClearsTheSessionAndAllowsReconnect(afterPresentation: Bool) {
        let id = UUID()
        let nextID = UUID()
        var state = VideoSessionState()
        state.begin(id)
        if afterPresentation {
            state.confirmFirstPresentation(id)
        }

        let interrupted = state.end(id, interrupted: true)
        let latePresentation = state.confirmFirstPresentation(id)
        let duplicateClose = state.end(id, interrupted: false)
        #expect(interrupted)
        #expect(!latePresentation)
        #expect(!duplicateClose)
        #expect(state.phase == .interrupted)
        #expect(state.sessionID == nil)

        let reconnected = state.begin(nextID)
        #expect(reconnected)
        #expect(state.phase == .waitingForFirstFrame)
        #expect(state.sessionID == nextID)
    }
}
