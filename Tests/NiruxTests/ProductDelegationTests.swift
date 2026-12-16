import AppKit
import XCTest
@testable import Nirux

@MainActor
final class ProductDelegationTests: XCTestCase {
    private func withToday(
        _ body: (UIFlowHarness, ProductRegister.Store, ProductRegister.Item, Plan.Store) throws -> Void
    ) throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let space = try NewTaskFlowTests.anchoredSpace(harness)
            shell.changeSpaceDefaults(spaceID: space.id) {
                $0.team = true
                $0.dayPlan = true
            }
            let plan = try XCTUnwrap(shell.planStore(ofSpace: space.id))
            let store = try XCTUnwrap(ProductRegister.Store(spaceID: space.id))
            let id = UUID()
            let saved = try store.update { try $0.add(.init(title: "A", detail: "First draft", criteria: ["Pass"]), id: id, at: Date()) }
            let item = try XCTUnwrap(saved.item(id))
            try shell.planProduct(item, in: space.id, at: Date())
            try body(harness, store, item, plan)
        }
    }

    private func open(_ line: String, in harness: UIFlowHarness) throws -> NewTaskPanel {
        let shell = harness.shell
        XCTAssertNil(shell.startTask(fromPlanLine: line, inSpace: shell.activeProfileID))
        let panel = try XCTUnwrap(shell.newTaskPanel)
        harness.waitUntil("the sheet knows its repository") { panel.info != nil }
        return panel
    }

    nonisolated private static func deliver(_ id: UUID, in store: ProductRegister.Store) throws {
        try store.update {
            for criterion in $0.item(id)?.brief.criteria ?? [] {
                try $0.record(.checked(criterion: criterion.text, passed: true, seen: .init(note: "Passed")), on: id, at: Date())
            }
            try $0.record(.delivered(version: "1.0"), on: id, at: Date())
        }
    }

    func testTodayOffersCurrentBriefWithOpenStepsWithoutRewritingThePlan() throws {
        try withToday { harness, store, item, plan in
            try plan.update {
                try $0.add(.init(id: "step", kind: .step, title: "Test both Macs", by: .user, at: 1), to: .under(item.dayID))
            }
            let before = plan.load().plan
            try store.update { try $0.edit(item.id, brief: .init(title: "B", detail: "Revised", criteria: ["Both reply"]), at: Date()) }
            let panel = try open(item.dayID, in: harness)
            XCTAssertEqual(panel.descriptionView.string, "B\n\nRevised\n\nDelivery criterion\nBoth reply\n\n- Test both Macs")
            XCTAssertEqual(panel.planLine, item.dayID)
            XCTAssertEqual(harness.alerts.count, 1)
            XCTAssertEqual(plan.load().plan, before)
            var request: NewTask.Request?
            panel.onStart = { request = $0 }
            panel.startAction(nil)
            XCTAssertEqual(request?.description, panel.descriptionView.string)
            XCTAssertEqual(request?.planLine, item.dayID)
            XCTAssertEqual(harness.alerts.count, 1)
        }
    }

    func testManuallyWrittenPlanTextCanBeKept() throws {
        try withToday { harness, _, item, plan in
            try plan.update {
                try $0.remove(item.dayID, by: .user)
                try $0.add(.init(id: item.dayID, kind: .todo, title: "Manual", by: .user, at: 2, detail: "Only iOS"), to: .top)
            }
            harness.alertResponses = [.alertSecondButtonReturn]
            let panel = try open(item.dayID, in: harness)
            XCTAssertEqual(harness.alerts.count, 1)
            XCTAssertEqual(panel.descriptionView.string, "Manual\n\nOnly iOS")
            var submitted: String?
            panel.onStart = { submitted = $0.description }
            panel.startAction(nil)
            XCTAssertEqual(submitted, "Manual\n\nOnly iOS")
            XCTAssertEqual(harness.alerts.count, 1)
        }
    }

    func testChangedBriefAndStepsRequireReviewBeforeAnEditedDraftCanStart() throws {
        try withToday { harness, store, item, plan in
            let panel = try open(item.dayID, in: harness)
            XCTAssertTrue(harness.alerts.isEmpty)
            panel.descriptionView.string = "My draft"
            var submitted: String?
            panel.onStart = { submitted = $0.description }
            try store.update { try $0.edit(item.id, brief: .init(title: "B"), at: Date()) }
            harness.alertResponses = [.alertSecondButtonReturn]
            panel.startAction(nil)
            XCTAssertNil(submitted)
            XCTAssertEqual(panel.descriptionView.string, "My draft")
            XCTAssertFalse(panel.isStarting)
            XCTAssertEqual(harness.alerts.count, 1)
            XCTAssertEqual(harness.alertDefaultButtons.last, "Keep Draft")
            try plan.update {
                try $0.add(.init(id: "step", kind: .step, title: "Check iOS", by: .user, at: 1), to: .under(item.dayID))
            }
            harness.alertResponses = [.alertFirstButtonReturn]
            panel.startAction(nil)
            XCTAssertNil(submitted)
            XCTAssertEqual(panel.descriptionView.string, "B\n\n- Check iOS")
            XCTAssertEqual(harness.alerts.count, 2)
            panel.descriptionView.string += "\nMy note"
            panel.startAction(nil)
            XCTAssertEqual(submitted, "B\n\n- Check iOS\nMy note")
        }
    }

    func testCancellingReviewKeepsTheDraftAndTheNewPlanTextRemainsAvailable() throws {
        try withToday { harness, _, item, plan in
            let panel = try open(item.dayID, in: harness)
            panel.descriptionView.string = "In the sheet"
            try plan.update {
                try $0.remove(item.dayID, by: .user)
                try $0.add(.init(id: item.dayID, kind: .todo, title: "In the plan", by: .user, at: 2), to: .top)
            }
            panel.onStart = { _ in XCTFail("Review must not start a task") }
            harness.alertResponses = [.cancel, .alertThirdButtonReturn]
            panel.startAction(nil)
            XCTAssertEqual(panel.descriptionView.string, "In the sheet")
            panel.startAction(nil)
            XCTAssertEqual(panel.descriptionView.string, "In the plan")
            XCTAssertEqual(harness.alerts.count, 2)
            XCTAssertFalse(panel.isStarting)
        }
    }

    func testDeliveredBeforeOpeningRefusesTheLine() throws {
        try withToday { harness, store, item, plan in
            try Self.deliver(item.id, in: store)
            let shell = harness.shell
            let refusal = shell.startTask(fromPlanLine: item.dayID, inSpace: shell.activeProfileID)
            XCTAssertTrue(refusal?.contains("delivered") == true)
            XCTAssertNil(shell.newTaskPanel)
            XCTAssertNil(plan.load().plan.line(item.dayID)?.workspaceID)
        }
    }

    func testDeliveredWithSheetOpenStopsBeforeCreatingAnything() throws {
        try withToday { harness, store, item, plan in
            let panel = try open(item.dayID, in: harness)
            panel.descriptionView.string = "Preserve this"
            let before = harness.shell.workspaces.map(\.id)
            try Self.deliver(item.id, in: store)
            panel.onStart = { _ in XCTFail("A delivered item reached task creation") }
            panel.startAction(nil)
            XCTAssertFalse(panel.errorLabel.isHidden)
            XCTAssertTrue(panel.errorLabel.stringValue.contains("delivered"))
            XCTAssertFalse(panel.isStarting)
            XCTAssertEqual(panel.descriptionView.string, "Preserve this")
            XCTAssertEqual(harness.shell.workspaces.map(\.id), before)
            XCTAssertTrue(harness.agentLaunches.isEmpty)
            XCTAssertNil(plan.load().plan.line(item.dayID)?.workspaceID)
            XCTAssertEqual(try store.load().item(item.id)?.sessions, [])
        }
    }

    func testDeliveryDuringNamingAbortsBeforeWorktreeCreation() throws {
        try withToday { harness, store, item, plan in
            let panel = try open(item.dayID, in: harness)
            let shell = harness.shell
            let before = shell.workspaces.map(\.id)
            shell.sideEffects.generateTaskNames = { _, _ in
                do { try Self.deliver(item.id, in: store) }
                catch { XCTFail(error.localizedDescription) }
                return nil
            }
            panel.startAction(nil)
            harness.waitUntil("task creation refused", timeout: .gitWork) { !panel.isStarting }
            XCTAssertTrue(panel.errorLabel.stringValue.contains("delivered"))
            XCTAssertEqual(shell.workspaces.map(\.id), before)
            XCTAssertTrue(shell.startingPlanLines.isEmpty)
            XCTAssertTrue(harness.agentLaunches.isEmpty)
            XCTAssertNil(plan.load().plan.line(item.dayID)?.workspaceID)
        }
    }

    func testDirectDelegationWithoutAPlanLineAlsoChecksTheRegister() throws {
        try withToday { harness, store, item, plan in
            try plan.update { try $0.remove(item.dayID, by: .user) }
            let shell = harness.shell
            shell.showProductRegister()
            let view = try XCTUnwrap(shell.productRegister)
            try store.update { try $0.edit(item.id, brief: .init(title: "B", criteria: ["Both reply"]), at: Date()) }
            view.delegate(item)
            let panel = try XCTUnwrap(shell.newTaskPanel)
            harness.waitUntil("the sheet knows its repository") { panel.info != nil }
            XCTAssertNil(panel.planLine)
            XCTAssertEqual(panel.descriptionView.string, "B\n\nDelivery criterion\nBoth reply")
            try Self.deliver(item.id, in: store)
            panel.onStart = { _ in XCTFail("A delivered item reached task creation") }
            panel.startAction(nil)
            XCTAssertTrue(panel.errorLabel.stringValue.contains("delivered"))
        }
    }

    func testOrdinaryLineKeepsItsTextStepsAndSheetEdits() throws {
        try withToday { harness, store, item, plan in
            try plan.update {
                try $0.add(.init(id: "plain", kind: .todo, title: "Other", by: .user, at: 2, detail: "Detail"), to: .top)
                try $0.add(.init(id: "step", kind: .step, title: "Read logs", by: .user, at: 3), to: .under("plain"))
            }
            let panel = try open("plain", in: harness)
            XCTAssertEqual(panel.descriptionView.string, "Other\n\nDetail\n\n- Read logs")
            try Self.deliver(item.id, in: store)
            panel.descriptionView.string += "\nEdited"
            var request: NewTask.Request?
            panel.onStart = { request = $0 }
            panel.startAction(nil)
            XCTAssertEqual(request?.description, "Other\n\nDetail\n\n- Read logs\nEdited")
            XCTAssertEqual(request?.planLine, "plain")
            XCTAssertTrue(harness.alerts.isEmpty)
        }
    }
}
