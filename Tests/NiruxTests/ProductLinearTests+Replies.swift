import XCTest
@testable import Nirux

extension ProductLinearTests {
    private func reopen(_ harness: UIFlowHarness) throws -> ProductRegisterView {
        harness.shell.dismissProduct()
        harness.shell.showProductRegister()
        let view = try XCTUnwrap(harness.shell.productRegister)
        harness.waitUntil("the reopened view read the issue") { view.linear.asking == nil }
        return view
    }

    /// The sending view is closed and released before the test lets Linear answer.
    private func withPendingWrite(
        _ result: LinearStandIn.Writing, keys: Keys = Keys(["demo": "lin_api_made_up"]), proof: Bool = true,
        _ body: (UIFlowHarness, ProductRegister.Store, LinearSync, Task<Void, Never>) throws -> Void
    ) throws {
        try withStatusSent(keys) { harness, store, _ in
            var source: ProductRegisterView? = try reopen(harness)
            let agreed = LinearSync(contentsOf: store.linearSyncFile)
            waitFor { [gate] in await gate.holdWrites() }
            defer { waitFor { [gate] in await gate.open() } }
            linear.write(result)
            try link(try XCTUnwrap(source), store)
            harness.waitUntil("the original write left") { linear.writesAsked == 1 }
            let sending = try XCTUnwrap(source?.linear.asking)
            if proof { try reachProof(try XCTUnwrap(source), store) }
            harness.shell.dismissProduct()
            source = nil
            XCTAssertNotEqual(LinearSync(contentsOf: store.linearSyncFile), agreed)
            try body(harness, store, agreed, sending)
        }
    }

    private func release(_ sending: Task<Void, Never>) {
        waitFor { [gate] in
            await gate.open()
            await sending.value
        }
        linear.write(.allowed)
    }

    private func assertConflict(_ view: ProductRegisterView) {
        XCTAssertTrue(shows("Linear says In Progress. This stage says In Review.", in: view))
        XCTAssertEqual(linear.writesAsked, 1)
        XCTAssertEqual(linear.sent, [])
    }

    func testLeadReopenBeforeRefusalDoesNotAuthorizeOverwrite() throws {
        try withPendingWrite(.refused) { harness, store, agreed, sending in
            let reopened = try reopen(harness)
            XCTAssertTrue(shows("Todo  ·  Ana", in: reopened))
            XCTAssertEqual(linear.writesAsked, 1)
            release(sending)
            XCTAssertEqual(reopened.linear.sync, agreed)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), agreed)
            linear.move("a1", to: "In Progress")
            readAgain(harness, reopened)
            assertConflict(reopened)
            assertConflict(try reopen(harness))
        }
    }

    func testReopeningAfterTheRefusalAlsoShowsTheConflict() throws {
        try withPendingWrite(.refused) { harness, store, agreed, sending in
            release(sending)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), agreed)
            linear.move("a1", to: "In Progress")
            assertConflict(try reopen(harness))
        }
    }

    func testLeadReopenBeforeRetryAfterDoesNotSendAgain() throws {
        try withPendingWrite(.allowed, proof: false) { harness, store, agreed, sending in
            let reopened = try reopen(harness)
            linear.refuse(429, ["Retry-After": "5400"])
            release(sending)
            linear.refuse(nil)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), agreed)
            XCTAssertGreaterThan(harness.shell.linearFailures["demo"]?.retry ?? .distantPast, Date(timeIntervalSinceNow: 5300))
            readAgain(harness, reopened)
            XCTAssertEqual(linear.writesAsked, 1)
            XCTAssertEqual(linear.sent, [])
            reopened.readLinear(at: Date(timeIntervalSinceNow: 5500))
            harness.waitUntil("Linear answers after the wait") { reopened.linear.asking == nil }
            XCTAssertEqual(linear.sent, ["In Progress"])
        }
    }

    func testALostReplyStillAllowsTheNextStageAfterReopening() throws {
        try withPendingWrite(.unanswered) { harness, store, _, sending in
            let reopened = try reopen(harness)
            let pending = reopened.linear.sync
            release(sending)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), pending)
            XCTAssertEqual(linear.sent, ["In Progress"])
            readAgain(harness, reopened)
            XCTAssertEqual(linear.sent, ["In Progress", "In Review"])
            XCTAssertEqual(linear.writesAsked, 2)
            XCTAssertEqual(reopened.linearConflicts, [])
        }
    }

    func testARefusalCannotRestoreSendingOrChangeAnotherTeam() throws {
        try withPendingWrite(.refused) { harness, store, _, sending in
            let reopened = try reopen(harness)
            try press("Stop sending", in: reopened)
            harness.waitUntil("the team is off") { reopened.linear.asking == nil }
            var other = LinearSync()
            other.turnOn([.build: .init(id: "other", name: "Other")], forTeam: "t2", in: "demo")
            try other.write(to: store.linearSyncFile)
            let current = try reopen(harness)
            release(sending)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), other)
            XCTAssertEqual(current.linear.sync, other)
            XCTAssertTrue(current.linear.refusals.isEmpty)
        }
    }

    func testReopenedViewKeepsTheOtherTeamAndDoesNotRepeatARefusal() throws {
        try withPendingWrite(.refused, proof: false) { harness, store, agreed, sending in
            let other: [ProductTask.Stage: LinearIssue.State] = [.build: .init(id: "other", name: "Other")]
            var pending = LinearSync(contentsOf: store.linearSyncFile)
            pending.turnOn(other, forTeam: "t2", in: "demo")
            try pending.write(to: store.linearSyncFile)
            let current = try reopen(harness)
            release(sending)
            var expected = agreed
            expected.turnOn(other, forTeam: "t2", in: "demo")
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), expected)
            XCTAssertEqual(current.linear.sync, expected)
            readAgain(harness, current)
            XCTAssertTrue(shows("This key can’t change the issue", in: current))
            XCTAssertEqual(linear.writesAsked, 1)
            XCTAssertTrue(linear.sent.isEmpty)
        }
    }

    func testARefusalDoesNotBelongToAReplacementKey() throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withPendingWrite(.refused, keys: keys) { harness, store, _, sending in
            keys.save("lin_api_made_up_2", for: "demo")
            let reopened = try reopen(harness)
            let before = reopened.linear.sync
            release(sending)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), before)
            XCTAssertEqual(reopened.linear.sync, before)
            linear.move("a1", to: "In Progress")
            readAgain(harness, reopened)
            assertConflict(reopened)
        }
    }

    func testALockedKeychainCannotTurnARefusalIntoALostSuccess() throws {
        let keys = Keys(["demo": "lin_api_made_up"])
        try withPendingWrite(.refused, keys: keys) { harness, store, agreed, sending in
            keys.fail(reads: true)
            release(sending)
            keys.fail()
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), agreed)
            linear.move("a1", to: "In Progress")
            assertConflict(try reopen(harness))
        }
    }

    func testARefusalCannotClearANewerRequestForTheSameStatus() throws {
        try withPendingWrite(.refused, proof: false) { harness, store, _, sending in
            let reopened = try reopen(harness)
            let issue = try XCTUnwrap(reopened.linear.readings.issues["a1"]?.issue)
            let access = try XCTUnwrap(reopened.linearAccess("demo"))
            let status = try XCTUnwrap(reopened.linear.sync.teams["t1"]?.says[.build])
            var newer = reopened.linear.sync
            newer.ask(status, of: issue, requestID: UUID(), from: .init(try XCTUnwrap(reopened.selected), access: access))
            try newer.write(to: store.linearSyncFile)
            reopened.linear.sync = newer
            release(sending)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), newer)
            XCTAssertEqual(reopened.linear.sync, newer)
            XCTAssertTrue(reopened.linear.refusals.isEmpty)
        }
    }

    func testARefusalCannotFollowTheSameIssueOntoANewLink() throws {
        try withPendingWrite(.refused) { harness, store, _, sending in
            let reopened = try reopen(harness)
            let task = try XCTUnwrap(reopened.selected)
            let issue = try XCTUnwrap(reopened.linear.readings.issues["a1"]?.issue)
            let link = try XCTUnwrap(task.brief.linear)
            harness.shell.dismissProduct()
            try store.update { register in
                var unlinked = task.brief
                unlinked.linearURL = ""
                try register.edit(task.id, brief: unlinked, at: Date())
                try register.edit(task.id, brief: task.brief, at: Date())
                try register.identify(task.id, as: issue, through: link, at: Date())
            }
            let current = try reopen(harness)
            XCTAssertEqual(current.selected?.stage, .proof)
            let before = current.linear.sync
            release(sending)
            XCTAssertEqual(LinearSync(contentsOf: store.linearSyncFile), before)
            XCTAssertEqual(current.linear.sync, before)
            XCTAssertTrue(current.linear.refusals.isEmpty)
            linear.move("a1", to: "In Progress")
            readAgain(harness, current)
            XCTAssertEqual(linear.writesAsked, 1)
            XCTAssertEqual(linear.sent, [])
        }
    }
}
