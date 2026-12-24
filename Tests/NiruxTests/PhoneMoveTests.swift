import CryptoKit
import NiruxCore
import XCTest
@testable import NiruxPhoneModel

@MainActor
final class PhoneMoveTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    private lazy var server = MoveServer()

    private func list() async throws -> TaskList {
        let phone = NiruxCloud.PairedPhone(.init(
            server: URL(string: "https://move.example.invalid")!, device: "phone", secret: "unused", token: .init(clientID: "test", clientSecret: "test")
        ))
        let token = try JSONDecoder().decode(NiruxCloud.DeviceToken.self, from: Data(#"{"token":"test","expiresAt":"2099-12-10T11:00:00.000Z"}"#.utf8))
        let link = PhoneLink(phone, key: P256.Signing.PrivateKey(), token: token, transport: { [server] in try server.answer($0) })
        let list = TaskList(link: link, gone: { _ in XCTFail("Unexpected unpair") })
        list.notes.restore(phone, in: NoteFiles(root: root, defaults: UserDefaults(suiteName: root.lastPathComponent)!, protection: []))
        addTeardownBlock { [root] in
            UserDefaults.standard.removePersistentDomain(forName: root.lastPathComponent)
            try? FileManager.default.removeItem(at: root)
        }
        await read(list)
        return list
    }

    private func read(_ list: TaskList) async {
        await list.loadStarts()
        await list.load()
    }

    private func offer(_ list: TaskList) -> SessionMove.Offer? { list.tasks.first.flatMap(list.moveOffer) }

    private func move(_ list: TaskList) async throws -> Bool {
        let machine = try XCTUnwrap(offer(list)?.machines.first)
        return await list.move(try XCTUnwrap(list.tasks.first), to: machine)
    }

    func testASessionGoesOnFromItsLastCopyOnAMachineThatHasItsAgent() async throws {
        let list = try await list()
        XCTAssertEqual(offer(list)?.machines.map(\.name), ["Studio box"], "neither the one without Claude nor the silent one")
        let moved = try await move(list)
        XCTAssertTrue(moved)
        XCTAssertEqual(server.asked.map { $0["machine"] as? String }, ["m1"])
        XCTAssertEqual(server.asked.map { $0["number"] as? Int }, [3])
        XCTAssertEqual(list.tasks.first?.owner, .cloud)
        XCTAssertNil(offer(list))
    }

    func testOnlyASessionWhoseMacIsAwayIsOffered() async throws {
        server.macs = [(isActive: true, isOn: true)]
        let list = try await list()
        XCTAssertNil(offer(list), "its Mac answers")

        server.macs = [(isActive: false, isOn: false)]
        await read(list)
        XCTAssertNil(offer(list), "a Mac whose switch is off is heard from once an hour")
        server.heard = 700
        await read(list)
        XCTAssertNotNil(offer(list))

        server.copy = nil
        await read(list)
        XCTAssertNil(offer(list), "nothing to go on from")
    }

    func testALostAnswerAsksForTheSameMoveAgain() async throws {
        let list = try await list()
        server.outcome = .lost
        var moved = try await move(list)
        XCTAssertFalse(moved)
        XCTAssertNotNil(list.moves["a"]?.problem)
        XCTAssertNil(offer(list)?.destination(of: list.moves["a"]), "it can be asked again")
        server.outcome = .taken
        moved = try await move(list)
        XCTAssertTrue(moved)
        XCTAssertEqual(Set(server.asked.compactMap { $0["id"] as? String }).count, 1)
    }

    func testARefusalSaysWhyAndTheNextMoveIsAnother() async throws {
        let list = try await list()
        server.outcome = .refused
        let moved = try await move(list)
        XCTAssertFalse(moved)
        XCTAssertEqual(list.moves["a"]?.problem, "Your Mac answered a moment ago. Try again in two minutes.")
        server.copy = 4
        _ = try await move(list)
        XCTAssertEqual(list.moves["a"]?.problem, "Your Mac left a newer copy. Try again to go on from it.")
        XCTAssertEqual(offer(list)?.copy.number, 4, "read again")
        server.outcome = .taken
        _ = try await move(list)
        XCTAssertEqual(server.asked.map { $0["number"] as? Int }, [3, 3, 4])
        XCTAssertEqual(Set(server.asked.compactMap { $0["id"] as? String }).count, 2)
    }

    func testASessionOnItsWayIsNotAskedAgain() async throws {
        let list = try await list()
        server.outcome = .unlisted
        _ = try await move(list)
        XCTAssertEqual(offer(list)?.destination(of: list.moves["a"])?.name, "Studio box")
        let again = try await move(list)
        XCTAssertFalse(again)
        XCTAssertEqual(server.asked.count, 1)
    }
}

/// nirux-cloud for one session whose Mac may be away.
private final class MoveServer: @unchecked Sendable {
    /// `unlisted`: taken, and the list doesn't say it yet.
    enum Outcome { case taken, unlisted, lost, refused }

    var macs = [(isActive: false, isOn: true)]
    var copy: Int? = 3
    /// How long ago the Mac last renewed the session's address.
    var heard: TimeInterval = 60
    var outcome = Outcome.taken
    private(set) var asked: [[String: Any]] = []
    private var machine: String?

    private var row: [String: Any] {
        var row: [String: Any] = ["id": "a", "title": "Test", "agent": "claude", "status": "idle"]
        row["owner"] = machine == nil ? "mac" : "cloud"
        row["wanted"] = row["owner"]
        row["copy"] = copy.map { ["number": $0, "at": "2026-12-24T04:00:00.000Z", "complete": true] as [String: Any] }
        row["machine"] = machine.map { ["id": $0, "name": "Studio box", "active": true] as [String: Any] }
        let seen = Date.now.addingTimeInterval(-heard).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        row["directMessagesV1"] = machine == nil ? ["target": UUID().uuidString, "mode": "send", "seenAt": seen] : nil
        return row
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        let url = try XCTUnwrap(request.url)
        func reply(_ object: Any, _ status: Int = 200) throws -> (Data, URLResponse) {
            (try JSONSerialization.data(withJSONObject: object), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
        switch url.lastPathComponent {
        case "protocol": return try reply(["version": 7, "macStartsV1": true, "machinesV1": true, "copiesV1": true] as [String: Any])
        case "tasks": return try reply([row])
        case "journal": return try reply([])
        case "starts":
            func box(_ id: String, _ name: String, _ agent: String, active: Bool) -> [String: Any] {
                ["id": id, "name": name, "system": "Its words", "agents": [["agent": agent, "ready": true]], "active": active]
            }
            let macs = macs.map { mac -> [String: Any] in [
                "source": "mac", "active": mac.isActive, "seenAt": "2026-12-24T04:00:00.000Z",
                "offer": (mac.isOn ? ["on": true, "name": "Studio Mac", "spaces": []] : ["on": false, "name": "Studio Mac"]) as [String: Any]
            ] }
            let machines = [box("m1", "Studio box", "claude", active: true), box("m2", "Codex box", "codex", active: true), box("m3", "Off box", "claude", active: false)]
            return try reply(["macs": macs, "machines": machines, "starts": []] as [String: Any])
        case "continue":
            asked.append(try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(request.httpBody)) as? [String: Any]))
            switch outcome {
            case .refused: return try reply(["error": "its words"], 409)
            case .lost: throw URLError(.networkConnectionLost)
            case .unlisted: return try reply(row)
            case .taken:
                machine = asked.last?["machine"] as? String
                return try reply(row)
            }
        default: throw URLError(.badURL)
        }
    }
}
