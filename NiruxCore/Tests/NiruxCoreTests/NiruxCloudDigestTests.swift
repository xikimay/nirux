import Foundation
import Testing
@testable import NiruxCore

/// What the phone's task list reads of a task, and what it sends back.
struct NiruxCloudDigestTests {
    static func entries(_ json: String) throws -> [NiruxCloud.Entry] {
        try JSONDecoder().decode([NiruxCloud.Entry].self, from: Data(json.utf8))
    }

    @Test func aDigestHoldsTheOpenWaitsAndTheNewestSteps() throws {
        let journal = try Self.entries(#"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"First question?"}},
         {"seq":2,"type":"wait.opened","data":{"wait":"w1"}},
         {"seq":3,"type":"wait.closed","data":{"wait":"w1","by":4}},
         {"seq":4,"type":"steps","data":{"steps":[{"kind":"tool","tool":"Read","target":"a.swift"}],"skipped":0}},
         {"seq":5,"type":"permission.requested","data":{"requestId":"w2","tool":"Bash","summary":"swift test"}},
         {"seq":6,"type":"steps","data":{"steps":[{"kind":"tool","tool":"Edit","target":"b.swift"},{"kind":"text","text":"Done."},{"kind":"todo","what":"x"}],"skipped":3}},
         {"seq":7,"type":"message","data":{"from":"agent","text":"Ship it?"}},
         {"seq":8,"type":"wait.opened","data":{"wait":"w3"}},
         {"seq":9,"type":"permission.requested","data":{"requestId":"w4","tool":"Write","summary":"notes.md"}},
         {"seq":10,"type":"permission.answered","data":{"requestId":"w4","allow":false}},
         {"seq":11,"type":"message","data":{"from":"agent","text":"Which branch?"}},
         {"seq":12,"type":"wait.opened","data":{"wait":"w5"}},
         {"seq":13,"type":"message","data":{"from":"user","text":"main","answers":"w5"}}]
        """#)
        let digest = NiruxCloud.Digest(journal)
        #expect(digest.waits == [
            NiruxCloud.Wait(id: "w2", ask: .permission(tool: "Bash", summary: "swift test"), answered: false),
            NiruxCloud.Wait(id: "w3", ask: .reply(said: "Ship it?"), answered: false),
            NiruxCloud.Wait(id: "w4", ask: .permission(tool: "Write", summary: "notes.md"), answered: true),
            NiruxCloud.Wait(id: "w5", ask: .reply(said: "Which branch?"), answered: true)
        ])
        #expect(digest.steps == [.tool("Edit", target: "b.swift"), .text("Done."), .unread("todo")])
        #expect(journal[5].data == .steps(digest.steps, skipped: 3))
    }

    /// A turn that ends without words never borrows the turn before's.
    @Test func aWaitWithoutWordsAsksForAReplyToNothing() throws {
        let digest = NiruxCloud.Digest(try Self.entries(#"""
        [{"seq":1,"type":"message","data":{"from":"agent","text":"Done?"}},
         {"seq":2,"type":"wait.opened","data":{"wait":"w0"}},
         {"seq":3,"type":"wait.closed","data":{"wait":"w0","by":4}},
         {"seq":4,"type":"wait.opened","data":{"wait":"w1"}}]
        """#))
        #expect(digest.waits == [NiruxCloud.Wait(id: "w1", ask: .reply(said: nil), answered: false)])
    }

    @Test func stepsGoBackAsTheyCame() throws {
        let data = NiruxCloud.EntryData.steps([.tool("Bash", target: "swift build"), .text("Built.")], skipped: 2)
        let written = try JSONEncoder().encode(data)
        #expect(try JSONDecoder().decode(NiruxCloud.EntryData.self, from: written) == data)
    }

    @Test func aTaskSaysItsSpaceAndAgentWhenTheServerDoes() throws {
        let tasks = try JSONDecoder().decode([NiruxCloud.TaskSummary].self, from: Data(#"""
        [{"id":"task_0000000001","title":"A","owner":"cloud","wanted":"cloud","status":"working","agent":"codex",
          "space":{"id":"s1","name":"Nirux","order":2}},
         {"id":"task_0000000002","title":"B","owner":"mac","wanted":"mac"},
         {"id":"task_0000000003","title":"C","owner":"cloud","wanted":"cloud","agent":"a-newer-one"}]
        """#.utf8))
        #expect(tasks[0].space == NiruxCloud.Space(id: "s1", name: "Nirux", order: 2) && tasks[0].agent == "codex")
        #expect(tasks[1].space == nil && tasks[1].agent == nil && tasks[1].status == nil)
        #expect(tasks[2].agent == "a-newer-one", "an agent this Nirux doesn't know leaves the task readable")
    }

    @Test(arguments: [
        (NiruxCloud.Command.permission(wait: "w2", allow: true), #"{"allow":true,"requestId":"w2","type":"permission.answer"}"#),
        (.message("Yes", answers: "w3"), #"{"answers":"w3","text":"Yes","type":"message"}"#),
        (.stop, #"{"type":"stop"}"#)
    ])
    func aCommandGoesToItsTaskOnce(command: NiruxCloud.Command, body: String) async throws {
        let sent = Box()
        let key = UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!
        let client = NiruxCloudClient(server: URL(string: "https://cloud.example.com")!, token: .init(clientID: "a", clientSecret: "b")) { request in
            sent.request = request
            let entry = #"{"seq":9,"type":"wait.closed","data":{"wait":"w2"}}"#
            return (Data(entry.utf8), HTTPURLResponse(url: request.url!, statusCode: 201, httpVersion: nil, headerFields: nil)!)
        }
        let entry = try await client.send(command, to: "task_0000000001", key: key)
        #expect(entry.seq == 9 && sent.request?.url?.path == "/tasks/task_0000000001/commands" && sent.request?.httpMethod == "POST")
        let json = try #require(sent.request?.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        #expect(json["idempotencyKey"] as? String == "6f9619ff-8b86-d011-b42d-00c04fc964ff" && json["taskId"] as? String == "task_0000000001")
        let sentBody = try JSONSerialization.data(withJSONObject: try #require(json["body"]), options: .sortedKeys)
        #expect(String(decoding: sentBody, as: UTF8.self) == body)
    }
}

private final class Box: @unchecked Sendable {
    var request: URLRequest?
}
