import Foundation
@testable import NiruxCore
import Testing

struct NiruxCloudCopyTests {
    @Test func aCopyGoesAsTheServerReadsIt() throws {
        let session = NiruxCloud.SessionCopy.Conversation(
            id: "3f9d", transcript: .init(from: 4, gzip: Data("zip".utf8)), memory: ["MEMORY.md": "- one"]
        )
        func json(_ code: NiruxCloud.SessionCopy.Code) throws -> NSDictionary? {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(NiruxCloud.SessionCopy(after: 2, through: 31, session: session, code: code)))
                as? NSDictionary
        }
        let conversation: NSDictionary = [
            "id": "3f9d", "transcript": ["from": 4, "gzip": "emlw"] as NSDictionary, "memory": ["MEMORY.md": "- one"] as NSDictionary
        ]
        #expect(try json(.repository(
            url: "https://github.com/acme/web.git", base: "b", branch: "fix/csv", head: "h", tree: "t", pack: Data("pack".utf8)
        )) == [
            "after": 2, "through": 31, "session": conversation,
            "code": [
                "kind": "repository", "url": "https://github.com/acme/web.git", "base": "b", "branch": "fix/csv", "head": "h", "tree": "t",
                "pack": "cGFjaw=="
            ] as NSDictionary
        ])
        #expect(try json(.folder(archive: Data("tar".utf8)))?["code"] as? NSDictionary == ["kind": "folder", "archive": "dGFy"])
    }

    @Test func theServerTakesACopyOrSaysWhereTheSessionStands() async throws {
        let copy = NiruxCloud.SessionCopy(
            after: 2, through: 31, session: .init(id: "3f9d", transcript: .init(from: 0, gzip: Data()), memory: [:]), code: .folder(archive: Data())
        )
        func leaves(_ status: Int, _ body: String) async throws -> NiruxCloud.CopyReceipt {
            let client = NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
                #expect($0.httpMethod == "PUT" && $0.url?.path == "/tasks/task_7/copy")
                return (Data(body.utf8), HTTPURLResponse(url: $0.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            return try await client.leave(copy, of: "task_7")
        }
        #expect(try await leaves(200, #"{"number":3,"at":"2026-12-24T04:00:00.000Z"}"#) == .taken(number: 3))
        #expect(try await leaves(409, #"{"owner":"cloud","number":5,"by":"machine","transcript":900}"#)
            == .refused(.init(owner: .cloud, number: 5, by: .machine, transcript: 900)))
        await #expect(throws: NiruxCloudClient.Failure.answered(status: 409, reason: "task not found")) {
            try await leaves(409, #"{"error":"task not found"}"#)
        }
    }

    @Test func aRemovalNamesTheCopyTheMacKnows() async throws {
        let client = NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
            #expect($0.httpMethod == "DELETE" && $0.url?.path == "/tasks/task_7/copy" && $0.url?.query == "number=3" && $0.httpBody == nil)
            return (Data(#"{"number":4}"#.utf8), HTTPURLResponse(url: $0.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try await client.removeCopy(3, of: "task_7") == .taken(number: 4))
    }

    @Test func aSessionComesBackWithItsCodeAsACopys() async throws {
        func back(_ code: String) async throws -> NiruxCloud.SessionCopy.Code? {
            let client = NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
                #expect($0.url?.path == "/tasks/task_7/session" && $0.url?.query == "side=mac&code=1")
                let body = #"{"session":{"id":"3f9d","transcript":"{}\n","memory":{},"code":\#(code)}}"#
                return (Data(body.utf8), HTTPURLResponse(url: $0.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            return try await client.session("task_7", side: .mac, asCopy: true)?.code
        }
        for code in [NiruxCloud.SessionCopy.Code.folder(archive: Data("tar".utf8)), .repository(
            url: "https://github.com/acme/web.git", base: "b", branch: "fix/csv", head: "h", tree: "t", pack: Data("pack".utf8)
        )] {
            #expect(try await back(String(decoding: JSONEncoder().encode(code), as: UTF8.self)) == code)
        }
        await #expect(throws: NiruxCloudClient.Failure.self) { try await back(#"{"kind":"disk"}"#) }
    }

    @Test(arguments: [
        ("mac", 2, "mac", false), ("cloud", 2, "mac", true), ("mac", 3, "machine", true), ("mac", 2, "machine", false), ("mac", 3, "mac", false),
        ("cloud", 1, "mac", false), ("mac", 1, "machine", false)
    ])
    func aPollSaysWhetherTheSessionLeftTheMac(owner: String, number: Int, by: String, left: Bool) async throws {
        let client = NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
            (Data(#"{"copy":{"owner":"\#(owner)","number":\#(number),"by":"\#(by)"}}"#.utf8),
             HTTPURLResponse(url: $0.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try await client.directMail("task_7", line: UUID(), offering: nil).copy?.hasLeft(after: 2) == left)
    }

    @Test(arguments: [(#"{"number":4,"at":"2026-12-24T04:00:00.000Z","complete":true}"#, 4), ("7", nil)])
    func aTaskListedNamesItsNewestCopy(copy: String, number: Int?) throws {
        let json = #"{"id":"task_7","title":"T","owner":"mac","wanted":"mac","copy":\#(copy)}"#
        let read = try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: Data(json.utf8)).copy
        #expect(read?.number == number && (read?.leftAt == nil) == (number == nil))
    }

    @Test func aMachineIsAskedToGoOnFromACopy() async throws {
        let id = UUID()
        let client = NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "a", clientSecret: "b")) { request in
            #expect(request.httpMethod == "POST" && request.url?.path == "/tasks/task_7/continue")
            let body = try #require(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? NSDictionary)
            #expect(body == ["id": id.uuidString, "machine": "m1", "number": 4])
            return (Data(#"{"id":"task_7","title":"T","owner":"cloud","wanted":"cloud"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        #expect(try await client.continueTask("task_7", from: 4, on: "m1", id: id).owner == .cloud)
    }

    @Test func aLineHandedOverWritesNothingAndReadsItsJournalAgainOnceBack() {
        let line = NiruxCloudLineTests.line().after(.started(taskID: "task_7")).after(.agent(.said("Done")))
        #expect(!line.kept.isEmpty)
        for line in [line.handedOver, line.after(.lost).handedOver] {
            #expect(line.step == .launch && line.taskID == "task_7" && line.kept.isEmpty)
            #expect(line.after(.launched(keys: UUID())).step == .resume)
        }
    }

    @Test func aLineIsSettledOnceItReadBackWhatItWrote() throws {
        var line = NiruxCloudLineTests.line().after(.started(taskID: "task_7"))
        #expect(line.settled == 0)
        line = line.after(.agent(.said("Done")))
        #expect(line.settled == nil, "not written yet")
        let kept = try #require(line.kept.first)
        line = line.after(.wrote(kept.key, seq: 2))
        #expect(line.settled == nil, "the entries before it weren't read")
        line = line.after(.read([.init(seq: 1, data: .unread("task.created")), .init(seq: 2, data: kept.data)]))
        #expect(line.settled == 2)
        #expect(line.after(.lost).settled == nil)
    }
}
