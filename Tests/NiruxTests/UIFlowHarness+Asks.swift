import XCTest
@testable import Nirux

extension UIFlowHarness {
    /// The inbox's card, its answers armed.
    func openAskCard() throws -> RequestCardView {
        shell.jumpToNextWaitingAgent()
        XCTAssertTrue(shell.requestsState.isInboxOpen)
        let inbox = try XCTUnwrap(shell.requestsState.inbox)
        inbox.layoutSubtreeIfNeeded()
        let card = try XCTUnwrap(inbox.chosenID.flatMap { inbox.cards[$0] })
        waitUntil("its answers take a click") { card.armedViews.keys.allSatisfy { card.canAnswer?($0) == true } }
        return card
    }
}
