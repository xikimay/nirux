import Foundation
import NiruxCore
import Testing

struct NiruxCloudPictureTests {
    @Test func aPictureUsesTheSameTaskAndCredentialsInBothDirections() async throws {
        let id = UUID()
        let bytes = Data([137, 80, 78, 71])
        let picture = try #require(NiruxCloud.Picture(id: id, format: .png, bytes: bytes))
        let server = NiruxCloudTests.server
        let client = NiruxCloudClient(server: server, token: NiruxCloudTests.token, bearer: "phone") { request in
            let url = try #require(request.url)
            #expect(url.path == "/tasks/task_1234567890/images/\(id.uuidString.lowercased())")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer phone")
            #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == NiruxCloudTests.token.clientID)
            if request.httpMethod == "PUT" {
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "image/png")
                #expect(request.httpBody == bytes)
                return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
            }
            #expect(request.httpMethod == "GET")
            #expect(request.value(forHTTPHeaderField: "Accept") == "image/*")
            return (bytes, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!)
        }
        try await client.upload(picture, to: "task_1234567890")
        #expect(try await client.image(id, of: "task_1234567890") == picture)
    }

    @Test func aReplyKeepsItsPicturesThroughARestartAndARepeat() throws {
        let ids = [UUID(), UUID()]
        let command = NiruxCloud.Command.message("", answers: "w", images: ids)
        let fields = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(command)) as? [String: Any])
        #expect(fields["images"] as? [String] == ids.map { $0.uuidString.lowercased() })
        let json = try JSONSerialization.data(withJSONObject: [
            "seq": 2, "type": "message", "data": ["from": "user", "answers": "w", "text": "", "images": ids.map(\.uuidString)] as [String: Any]
        ])
        let entry = try JSONDecoder().decode(NiruxCloud.Entry.self, from: json)
        #expect(entry.data.answer(otherThan: command) == nil)
        #expect(entry.data.answer(otherThan: .message("", answers: "w", images: ids.reversed())) != nil)
        let journal = [NiruxCloud.Entry(seq: 1, data: .waitOpened("w")), entry]
        #expect(NiruxCloud.Digest(journal).waits.first?.answered == true)
        #expect(NiruxCloud.Moment.timeline(journal) == [.said(seq: 2, by: .user, text: "", images: ids)])
        let resumed = NiruxCloud.Runner.resuming(journal, at: [.init(name: "w")]).runner
        #expect(resumed.toGive == [.init(seq: 2, stop: "w", reply: .text("", images: ids))])
    }

    @Test func aMacAnnouncesImageSupportOncePerRunEvenWhenItsJournalAlreadySaysSo() throws {
        let first = NiruxCloud.Runner().after(.speaks(7))
        let entry = try #require(first.write.first)
        #expect(first.runner.after(.speaks(7)).write.isEmpty)
        let resumed = NiruxCloud.Runner.resuming([.init(seq: 1, data: entry)], at: []).runner
        #expect(resumed.after(.speaks(7)).write == [.speaks(.mac, version: 7)])
        let data = try JSONEncoder().encode(entry)
        #expect(try JSONDecoder().decode(NiruxCloud.EntryData.self, from: data) == entry)
    }
}
