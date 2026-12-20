import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneStopTests: XCTestCase {
    private func asked(_ state: AgentStop.State? = nil) throws -> AgentStops {
        var stops = AgentStops()
        stops.runs("t1", in: "a")
        let stop = try XCTUnwrap(stops.ask(in: "a", id: UUID()))
        if let state { stops.hear(state, of: stop.id, in: "a") }
        return stops
    }

    func testAStopNamesTheTurnOnScreenAndIsAskedOnce() throws {
        var stops = try asked()
        XCTAssertEqual(stops.asked["a"]?.turn, "t1")
        XCTAssertNil(stops.ask(in: "a", id: UUID()))
        stops.runs("t2", in: "a")
        XCTAssertNil(stops.ask(in: "a", id: UUID()), "the first may still be on its way")
        XCTAssertEqual(stops.asked["a"]?.turn, "t1")
    }

    func testNothingStopsWithoutARunningTurn() {
        var stops = AgentStops()
        XCTAssertNil(stops.ask(in: "a", id: UUID()))
        stops.runs("t1", in: "a")
        stops.runs(nil, in: "a")
        XCTAssertFalse(stops.canStop("a"))
    }

    func testOnlyAStopThatPressedNothingCanBeAskedAgain() throws {
        for state: AgentStop.State in [.refused(.permission), .refused(.expired), .failed("offline")] {
            XCTAssertTrue(try asked(state).canStop("a"), "\(state)")
        }
        for state: AgentStop.State in [.requested, .stopped, .unconfirmed] {
            XCTAssertFalse(try asked(state).canStop("a"), "\(state)")
        }
    }

    func testWhatBecameOfAStopLeavesWithWhatItSpeaksOf() throws {
        func after(_ state: AgentStop.State, then turn: String?) throws -> AgentStop.State? {
            var stops = try asked(state)
            stops.runs(turn, in: "a")
            return stops.asked["a"]?.state
        }
        XCTAssertEqual(try after(.stopped, then: nil), .stopped)
        XCTAssertNil(try after(.stopped, then: "t2"))
        XCTAssertEqual(try after(.unconfirmed, then: nil), .unconfirmed)
        XCTAssertNil(try after(.unconfirmed, then: "t2"))
        XCTAssertNil(try after(.refused(.permission), then: nil))
        XCTAssertEqual(try after(.resumed, then: "t2"), .resumed)
        XCTAssertNil(try after(.resumed, then: nil))
    }

    func testTheTurnAMessageStartedCanBeStopped() throws {
        var stops = try asked()
        let id = try XCTUnwrap(stops.asked["a"]?.id)
        stops.runs("t2", in: "a")
        stops.hear(.resumed, of: id, in: "a")
        XCTAssertEqual(stops.asked["a"]?.state, .resumed)
        XCTAssertEqual(stops.ask(in: "a", id: UUID())?.turn, "t2")
    }

    func testALateAnswerToAnEarlierStopChangesNothing() throws {
        var stops = try asked(.refused(.expired))
        let earlier = try XCTUnwrap(stops.asked["a"]?.id)
        XCTAssertNotNil(stops.ask(in: "a", id: UUID()))
        stops.hear(.stopped, of: earlier, in: "a")
        XCTAssertEqual(stops.asked["a"]?.state, .requested)
    }

    func testALostConnectionIsUnconfirmedAndARefusalIsNot() async throws {
        let failures: [(any Error, Bool)] = [
            (URLError(.networkConnectionLost), true), (URLError(.notConnectedToInternet), false),
            (NiruxCloudClient.Failure.answered(status: 409, reason: "gone"), false)
        ]
        for (error, unconfirmed) in failures {
            let list = try list()
            list.stops.runs("t1", in: "a")
            list.sendStop = { _, _ in throw error }
            await list.stopTurn(in: "a")
            let state = try XCTUnwrap(list.stops.asked["a"]?.state)
            XCTAssertEqual(state == .unconfirmed, unconfirmed, "\(state)")
        }
    }

    func testWithoutAServerThatStopsNothingIsAsked() async throws {
        let list = try list()
        list.stops.runs("t1", in: "a")
        await list.stopTurn(in: "a")
        XCTAssertNil(list.stops.asked["a"])
    }

    private func list() throws -> TaskList {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock {
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
        }
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://stop.example")!, device: "phone", secret: "unused", token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { _ in throw URLError(.badURL) })
        let list = TaskList(link: link, gone: { _ in })
        list.notes.restore(phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        return list
    }
}
