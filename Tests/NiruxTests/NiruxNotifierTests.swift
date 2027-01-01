import UserNotifications
import XCTest
@testable import Nirux

/// A fresh install's permission to notify, asked at its first notification
/// (PermissionsOnDemand), through doubles: xctest never reaches
/// UNUserNotificationCenter.
@MainActor
final class NiruxNotifierTests: XCTestCase {
    private func notifier(delivering delivered: @escaping (String) -> Void) -> NiruxNotifier {
        _ = NSApplication.shared
        let notifier = NiruxNotifier()
        notifier.isAvailable = true
        notifier.deliver = { delivered($0.content.subtitle) }
        return notifier
    }

    func testTheFirstNotificationAsksOnceAndWhatCameMeanwhileShowsOnceGiven() {
        for granted in [true, false] {
            var delivered: [String] = []
            var answers: [@MainActor @Sendable (Bool) -> Void] = []
            var asked = 0
            let notifier = notifier { delivered.append($0) }
            notifier.authorize = { answers.append($0) }
            notifier.asksOnFirstNotification = { asked += 1 }
            notifier.postSetupFailure(workspaceID: "1", workspaceTitle: "first")
            notifier.postSetupFailure(workspaceID: "2", workspaceTitle: "meanwhile")
            XCTAssertEqual(asked, 1)
            XCTAssertEqual(answers.count, 1)
            XCTAssertEqual(delivered, [])
            answers.first?(granted)
            XCTAssertEqual(delivered, granted ? ["first", "meanwhile"] : [])
            notifier.postSetupFailure(workspaceID: "3", workspaceTitle: "after")
            XCTAssertEqual(delivered.last, "after", "macOS shows or drops it")
            XCTAssertEqual(answers.count, 1)
        }
    }

    func testAnUpdateThatWaitsForThePermissionKeepsTheSound() {
        let notifier = notifier { _ in }
        var delivered: [UNNotificationRequest] = [], answer: (@MainActor @Sendable (Bool) -> Void)?
        notifier.deliver = { delivered.append($0) }
        notifier.authorize = { answer = $0 }
        notifier.asksOnFirstNotification = {}
        for (title, isUpdate) in [("1", false), ("2", true)] {
            XCTAssertTrue(notifier.postSignedOut(workspaceID: "w", columnIndex: nil, title: title, body: "", isUpdate: isUpdate))
        }
        answer?(true)
        XCTAssertEqual(delivered.map(\.content.title), ["2"])
        XCTAssertNotNil(delivered.first?.content.sound)
    }

    func testAHeldMessageRingsOverNiruxAndOpensItsColumn() throws {
        let notifier = notifier { _ in }
        var delivered: UNNotificationRequest?
        notifier.deliver = { delivered = $0 }
        notifier.postMissionHold(workspaceID: "w", title: "Reader", column: 2, body: "Send or clear your draft.")
        let request = try XCTUnwrap(delivered)
        XCTAssertTrue(request.content.title.contains("Reader"))
        XCTAssertEqual(request.content.body, "Send or clear your draft.")
        XCTAssertEqual(request.content.userInfo["workspaceID"] as? String, "w")
        XCTAssertEqual(request.content.userInfo["columnIndex"] as? Int, 2)
        XCTAssertEqual(NiruxNotifier.presentation(overNirux: request.identifier), [.banner, .list, .sound])
    }

    func testAnInstallFromBeforePostsAtOnce() {
        var delivered: [String] = []
        let notifier = notifier { delivered.append($0) }
        notifier.authorize = { _ in XCTFail("asked at launch") }
        notifier.postSetupFailure(workspaceID: "1", workspaceTitle: "first")
        XCTAssertEqual(delivered, ["first"])
    }
}
