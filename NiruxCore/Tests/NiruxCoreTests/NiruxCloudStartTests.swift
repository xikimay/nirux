import Foundation
import NiruxCore
import Testing

/// The Mac's side of POST /starts/mac, as packages/protocol's StartMac reads it.
struct NiruxCloudStartTests {
    private static let id = UUID(uuidString: "0F2B6D8E-2C1A-4E6B-9C3D-1A2B3C4D5E6F")!

    private actor Server {
        private(set) var bodies: [String] = []
        private(set) var secrets: [String?] = []

        func answer(_ request: URLRequest, _ status: Int, _ body: String) -> (Data, URLResponse) {
            bodies.append(request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "")
            secrets.append(request.value(forHTTPHeaderField: "X-Nirux-Source"))
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func client(_ server: Server, _ status: Int = 200, _ body: String = "{}") -> NiruxCloudClient {
        NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
            #expect($0.url?.path == "/starts/mac" && $0.httpMethod == "POST")
            return await server.answer($0, status, body)
        }
    }

    private static func objects(_ bodies: [String]) throws -> [NSDictionary] {
        try bodies.map { try #require(JSONSerialization.jsonObject(with: Data($0.utf8)) as? NSDictionary) }
    }

    @Test func eachOfferGoesWithItsRevisionAndTheMacsSecret() async throws {
        let server = Server()
        let space = NiruxCloud.StartOffer.Space(.init(id: "s1", name: "Studio", order: 2), places: [.init(id: "p1", name: "nirux")], agents: [.codex, .claude])
        let head = #"{"head":{"id":"\#(Self.id.uuidString.lowercased())","source":"mac","space":"s1","place":"p1","agent":"codex","text":"Go"}}"#
        let offer = NiruxCloud.StartOffer(name: "Mac", spaces: [space])
        let asked = try #require(try await Self.client(server, 200, head).pollStarts(offer, revision: 7, secret: "mine"))
        #expect(asked == .init(id: Self.id, source: "mac", space: "s1", place: "p1", agent: .codex, text: "Go"))
        #expect(try await Self.client(server).pollStarts(.init(name: "Mac", spaces: nil), revision: 8, secret: "mine") == nil)
        let sent = try Self.objects(await server.bodies)
        #expect(sent == [
            ["type": "poll", "revision": 7, "offer": ["on": true, "name": "Mac", "spaces": [
                ["id": "s1", "name": "Studio", "order": 2, "places": [["id": "p1", "name": "nirux"]], "agents": ["codex", "claude"]]
            ]]],
            ["type": "poll", "revision": 8, "offer": ["on": false, "name": "Mac"]]
        ])
        #expect(await server.secrets == ["mine", "mine"])
        #expect(offer.takes(asked))
    }

    @Test func anOfferTakesOnlyWhatItLists() {
        let offer = NiruxCloud.StartOffer(name: "Mac", spaces: [
            .init(.init(id: "repo", name: "Repo", order: 0), places: [.init(id: "p1", name: "nirux")], agents: [.claude]),
            .init(.init(id: "plain", name: "Plain", order: 1), places: [], agents: [.claude])
        ])
        func asks(_ space: String, _ place: String?, _ agent: NiruxCloud.Agent = .claude) -> NiruxCloud.StartRequest {
            .init(id: Self.id, source: "mac", space: space, place: place, agent: agent, text: "Go")
        }
        #expect(offer.takes(asks("repo", "p1")) && offer.takes(asks("plain", nil)))
        for refused in [asks("repo", nil), asks("repo", "p2"), asks("plain", "p1"), asks("repo", "p1", .codex), asks("other", nil)] {
            #expect(!offer.takes(refused))
        }
        #expect(!NiruxCloud.StartOffer(name: "Mac", spaces: nil).takes(asks("plain", nil)))
    }

    @Test func aGrantIsOneOnlyWhenTheServerSaysSo() async throws {
        #expect(try await Self.client(Server(), 200, #"{"granted":true}"#).takeStart(Self.id, secret: "mine"))
        #expect(try await !Self.client(Server()).takeStart(Self.id, secret: "mine"))
        #expect(try await !Self.client(Server(), 409, #"{"error":"this start is not available"}"#).takeStart(Self.id, secret: "mine"))
        await #expect(throws: NiruxCloudClient.Failure.self) {
            try await Self.client(Server(), 500, "{}").takeStart(Self.id, secret: "mine")
        }
    }

    @Test func anEndSaysWhyInWordsTheServerTakes() async throws {
        let server = Server()
        try await Self.client(server).finishStart(Self.id, .started, secret: "mine")
        try await Self.client(server).finishStart(Self.id, .refused("No\u{1B}[31m disk\n" + String(repeating: "é", count: 600)), secret: "mine")
        try await Self.client(server, 409, #"{"error":"this start is not available"}"#).finishStart(Self.id, .refused(" \u{7} "), secret: "mine")
        let ends = try Self.objects(await server.bodies)
        #expect(ends[0] == ["type": "finish", "id": Self.id.uuidString, "state": "started"])
        let detail = try #require(ends[1]["detail"] as? String)
        #expect(detail.hasPrefix("No [31m disk é") && detail.utf16.count == 500)
        #expect(ends[2] == ["type": "finish", "id": Self.id.uuidString, "state": "refused"])
    }

    @Test func aServerSaysWhetherItTakesStartsAndShowsAntigravitysThreads() async throws {
        func capabilities(_ body: String) async throws -> NiruxCloudClient.Capabilities {
            try await NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
                (Data(body.utf8), HTTPURLResponse(url: $0.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }.capabilities()
        }
        let current = try await capabilities(#"{"version":7,"macStartsV1":true,"agyThreadsV1":true}"#)
        #expect(current.macStartsV1 == true && current.agyThreadsV1 == true)
        let older = try await capabilities(#"{"version":7}"#)
        #expect(older.macStartsV1 == nil && older.agyThreadsV1 == nil)
    }
}
