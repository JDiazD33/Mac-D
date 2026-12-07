import Foundation
import MacDPointer
import Testing

@Test func firstPresentationOpensOnlyTheAuthorizedSession() {
    let sessionID = UUID()
    let otherID = UUID()
    var gate = PointerSessionGate()

    #expect(!gate.allowsInput(sessionID: sessionID))
    let openedWithoutSession = gate.acknowledgeFirstPresentation(sessionID: sessionID)
    #expect(!openedWithoutSession)

    gate.beginAuthorizedSession(sessionID)
    #expect(!gate.allowsInput(sessionID: sessionID))
    let openedForOtherSession = gate.acknowledgeFirstPresentation(sessionID: otherID)
    #expect(!openedForOtherSession)
    #expect(!gate.allowsInput(sessionID: sessionID))

    let openedForCurrentSession = gate.acknowledgeFirstPresentation(sessionID: sessionID)
    #expect(openedForCurrentSession)
    #expect(gate.allowsInput(sessionID: sessionID))
    #expect(!gate.allowsInput(sessionID: otherID))
}

@Test func replacementSessionRequiresItsOwnFirstPresentation() {
    let oldID = UUID()
    let newID = UUID()
    var gate = PointerSessionGate()
    gate.beginAuthorizedSession(oldID)
    let openedForOldSession = gate.acknowledgeFirstPresentation(sessionID: oldID)
    #expect(openedForOldSession)

    gate.beginAuthorizedSession(newID)
    let openedForStaleAcknowledgement = gate.acknowledgeFirstPresentation(sessionID: oldID)
    #expect(!openedForStaleAcknowledgement)
    #expect(!gate.allowsInput(sessionID: oldID))
    #expect(!gate.allowsInput(sessionID: newID))

    gate.endSession(oldID)
    let openedForNewSession = gate.acknowledgeFirstPresentation(sessionID: newID)
    #expect(openedForNewSession)
    #expect(gate.allowsInput(sessionID: newID))
    #expect(!gate.allowsInput(sessionID: oldID))
}

@Test(arguments: [false, true])
func closedSessionRejectsLateAcknowledgementsAndInput(hasPresented: Bool) {
    let sessionID = UUID()
    var gate = PointerSessionGate()
    gate.beginAuthorizedSession(sessionID)
    if hasPresented {
        let opened = gate.acknowledgeFirstPresentation(sessionID: sessionID)
        #expect(opened)
    }

    gate.endSession(sessionID)
    gate.endSession(sessionID)

    #expect(!gate.allowsInput(sessionID: sessionID))
    let reopened = gate.acknowledgeFirstPresentation(sessionID: sessionID)
    #expect(!reopened)
    #expect(!gate.allowsInput(sessionID: sessionID))
}

@Test func repeatedCallsPreserveCurrentSessionReadiness() {
    let sessionID = UUID()
    var gate = PointerSessionGate()

    gate.beginAuthorizedSession(sessionID)
    gate.beginAuthorizedSession(sessionID)
    #expect(!gate.allowsInput(sessionID: sessionID))
    let opened = gate.acknowledgeFirstPresentation(sessionID: sessionID)
    #expect(opened)

    gate.beginAuthorizedSession(sessionID)
    let openedAgain = gate.acknowledgeFirstPresentation(sessionID: sessionID)
    #expect(!openedAgain)
    #expect(gate.allowsInput(sessionID: sessionID))
}
