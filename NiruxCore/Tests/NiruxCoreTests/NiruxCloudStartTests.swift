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
        let space = NiruxCloud.StartOffer.Space(.init(id: "s1", name: "Studio", order: 2), places: [
            .init(id: "p1", name: "nirux", repository: .init(url: "https://github.com/acme/web.git", branch: "main")), .init(id: "p2", name: "Notes")
        ], agents: [.codex, .claude])
        let head = #"{"head":{"id":"\#(Self.id.uuidString.lowercased())","source":"mac","space":"s1","place":"p1","agent":"codex","text":"Go"}}"#
        let offer = NiruxCloud.StartOffer(name: "Mac", spaces: [space])
        let asked = try #require(try await Self.client(server, 200, head).pollStarts(offer, revision: 7, secret: "mine"))
        #expect(asked == .init(id: Self.id, source: "mac", space: "s1", place: "p1", agent: .codex, text: "Go"))
        #expect(try await Self.client(server).pollStarts(.init(name: "Mac", spaces: nil), revision: 8, secret: "mine") == nil)
        let sent = try Self.objects(await server.bodies)
        #expect(sent == [
            ["type": "poll", "revision": 7, "offer": ["on": true, "name": "Mac", "spaces": [
                ["id": "s1", "name": "Studio", "order": 2, "places": [
                    ["id": "p1", "name": "nirux", "repository": ["url": "https://github.com/acme/web.git", "branch": "main"]], ["id": "p2", "name": "Notes"]
                ], "agents": ["codex", "claude"]]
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

    // MARK: - A phone's side

    private static func phone(_ server: Server, _ body: String) -> NiruxCloudClient {
        NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
            #expect($0.url?.path == "/starts")
            return await server.answer($0, 200, body)
        }
    }

    @Test func aPhoneSendsAndCancelsUnderItsID() async throws {
        let server = Server()
        let client = Self.phone(server, #"{"id":"\#(Self.id.uuidString.lowercased())","state":"started","at":"2026-12-19T13:00:00.000Z","taskId":"task_1"}"#)
        let receipt = try await client.start(.init(id: Self.id, source: "mac", space: "s1", place: nil, agent: .claude, text: "Go"))
        #expect(receipt == .init(id: Self.id, state: .started, taskId: "task_1"))
        _ = try await client.start(.init(id: Self.id, source: "mac", space: "s1", place: "p1", agent: .claude, machine: "m1", text: "Go"))
        _ = try await client.cancelStart(Self.id)
        #expect(try Self.objects(await server.bodies) == [
            ["type": "send", "start": ["id": Self.id.uuidString, "source": "mac", "space": "s1", "agent": "claude", "text": "Go"]],
            ["type": "send", "start": [
                "id": Self.id.uuidString, "source": "mac", "space": "s1", "place": "p1", "agent": "claude", "machine": "m1", "text": "Go"
            ]],
            ["type": "cancel", "id": Self.id.uuidString]
        ])
    }

    @Test func aListingSaysWhereAndWhyNot() async throws {
        let space = #"{"id":"s1","name":"Studio","order":1,"places":[{"id":"p1","name":"nirux"},{"id":"p2","name":"site"}],"agents":["claude","codex"]}"#
        func mac(_ source: String, _ active: Bool, _ offer: String) -> String {
            #"{"source":"\#(source)","active":\#(active),"seenAt":"2026-12-19T13:00:00.000Z","offer":\#(offer)}"#
        }
        func listing(_ macs: String...) async throws -> NiruxCloud.StartListing {
            try await Self.phone(Server(), #"{"macs":[\#(macs.joined(separator: ","))],"starts":[]}"#).starts()
        }
        let ready = mac("a", true, #"{"on":true,"name":"Studio Mac","spaces":[\#(space)]}"#)
        let found = try await listing(
            ready, mac("b", false, #"{"on":false,"name":"Mini"}"#),
            mac("c", false, #"{"on":true,"name":"Air","spaces":[\#(space)]}"#), mac("d", true, #"{"on":true,"name":"Pro","spaces":[]}"#)
        )
        #expect(found.options.map(\.source) == ["a"] && found.options.map(\.space.id) == ["s1"])
        #expect(found.obstacles(to: nil) == [])
        #expect(found.options[0].destination().map(found.obstacles(to:)) == [])
        #expect(found.obstacles(to: .init(source: "c", space: "s1", place: "p1", agent: .claude)) == [.away(mac: "Air")], "another Mac is ready")
        let none = try await listing(
            mac("b", false, #"{"on":false,"name":"Mini"}"#),
            mac("c", false, #"{"on":true,"name":"Air","spaces":[\#(space)]}"#), mac("d", true, #"{"on":true,"name":"Pro","spaces":[]}"#)
        )
        #expect(none.obstacles(to: nil) == [.off(mac: "Mini"), .away(mac: "Air"), .nothingShared(mac: "Pro")])
        #expect(try await listing().obstacles(to: nil) == [.noMac])
        #expect(found.macs.map(\.heardAt) == Array(repeating: Date(timeIntervalSince1970: 1_797_685_200), count: 4))

        let option = try #require(found.options.first)
        let first = PhoneStart.Destination(source: "a", space: "s1", place: "p1", agent: .claude)
        #expect(option.destination() == first)
        var picked = first
        (picked.place, picked.agent) = ("p2", .codex)
        #expect(option.destination(keeping: picked) == picked)
        #expect(option.takes(picked))
        picked.place = nil
        #expect(!option.takes(picked))
        picked.place = "gone"
        #expect(!option.takes(picked) && option.destination(keeping: picked) == picked)
    }

    @Test func aMachineTakesTheSpacesOfAnAwayMac() async throws {
        let repository = #","repository":{"url":"https://github.com/acme/web.git","branch":"main"}"#
        func space(_ id: String, _ places: String) -> String { #"{"id":"\#(id)","name":"\#(id)","order":1,"places":[\#(places)],"agents":["codex","claude"]}"# }
        let spaces = space("s1", #"{"id":"p0","name":"Notes"},{"id":"p1","name":"web"\#(repository)}"#) + "," + space("s2", "")
        func machine(_ id: String, _ agents: String, active: Bool = true) -> String {
            #"{"id":"\#(id)","name":"\#(id)","system":"Its words","agents":[\#(agents)],"active":\#(active),"seenAt":"2026-12-19T13:00:00.000Z"}"#
        }
        let ready = #"{"agent":"claude","ready":true},{"agent":"codex","ready":true},{"agent":"newer","ready":true}"#
        let signedOut = #"{"agent":"claude","ready":false,"detail":"Claude Code isn’t signed in."}"#
        func listing(awake: Bool, _ machines: String...) async throws -> NiruxCloud.StartListing {
            let mac = #"{"source":"a","active":\#(awake),"seenAt":"2026-12-19T13:00:00.000Z","offer":{"on":true,"name":"Air","spaces":[\#(spaces)]}}"#
            return try await Self.phone(Server(), #"{"macs":[\#(mac)],"machines":[\#(machines.joined(separator: ","))],"starts":[]}"#).starts()
        }
        let away = try await listing(awake: false, machine("m1", ready), machine("m2", signedOut), machine("m3", ready, active: false))
        #expect(away.obstacles(to: nil) == [])
        let (repo, plain) = try (#require(away.options.first), #require(away.options.last))
        #expect(repo.hosts.map(\.id) == [.machine("m1")])
        #expect(repo.hosts[0].places.map(\.id) == ["p1"], "nothing says where to clone the other")
        let first = PhoneStart.Destination(source: "a", space: "s1", place: "p1", agent: .codex, machine: "m1")
        #expect(repo.destination() == first.with(\.place, "p0"), "the space's usual agent, and its usual place, not taken there")
        #expect(repo.takes(first))
        #expect(repo.takes(first.with(\.place, nil)), "a new folder")
        #expect(!repo.takes(first.with(\.place, "p0")) && !repo.takes(first.with(\.machine, nil)))
        #expect(plain.destination() == .init(source: "a", space: "s2", place: nil, agent: .codex, machine: "m1"))
        #expect(away.obstacles(to: first.with(\.machine, nil)) == [.away(mac: "Air")])
        #expect(away.obstacles(to: first.with(\.machine, "m3")) == [.machineAway(name: "m3")])

        let awake = try await listing(awake: true, machine("m1", ready))
        let option = try #require(awake.options.first)
        #expect(option.hosts.map(\.id) == [.mac, .machine("m1")] && option.destination()?.machine == nil)
        #expect(option.destination(keeping: .init(source: "a", space: "s1", place: "p1", agent: .claude, machine: "m1"))?.machine == "m1")
        let notes = PhoneStart.Destination(source: "a", space: "s1", place: "p0", agent: .claude)
        #expect(option.destination(keeping: notes) == notes)
        let moved = try #require(option.destination(keeping: notes.with(\.machine, "m1")))
        #expect(moved.place == "p0" && !option.takes(moved), "a person picks another repository")
        let folder = PhoneStart.Destination(source: "a", space: "s1", place: nil, agent: .agy, machine: "m1")
        #expect(option.destination(keeping: folder) == folder.with(\.agent, .codex))
        #expect(option.destination(keeping: folder.with(\.space, "s2"))?.place == "p0", "another space starts afresh")
        let slept = try #require(plain.destination(keeping: notes))
        #expect(slept == .init(source: "a", space: "s2", place: nil, agent: .claude) && !plain.takes(slept), "a person picks the machine")

        let stuck = try await listing(awake: false, machine("m2", signedOut), machine("m3", ready, active: false))
        #expect(stuck.options.isEmpty)
        #expect(stuck.obstacles(to: nil) == [
            .away(mac: "Air"), .noAgent(machine: "m2", why: "Claude Code isn’t signed in."), .machineAway(name: "m3")
        ])
    }

    private static func asking(_ text: String = "Go") -> PhoneStart {
        var start = PhoneStart()
        start.destination = .init(source: "a", space: "s1", place: nil, agent: .claude)
        start.text = text
        return start
    }

    @Test(arguments: [
        (nil, false), (.queued, false), (.claimed, false), (.started, false), (.uncertain, false),
        (.refused, true), (.cancelled, true), (.expired, true)
    ] as [(NiruxCloud.StartReceipt.State?, Bool)])
    func anotherIDGoesOnlyOnceNothingCanComeOfTheFirst(state: NiruxCloud.StartReceipt.State?, again: Bool) {
        var start = Self.asking()
        let next = UUID()
        let asked = start.ask(id: Self.id)
        #expect(asked)
        if let state { start.hear(.init(id: Self.id, state: state)) }
        let askedAgain = start.ask(id: next)
        #expect(askedAgain == again)
        #expect(start.request?.id == (again ? next : Self.id))
        #expect(start.text == "Go")
    }

    @Test(arguments: [(.queued, false), (.refused, true), (.expired, true), (.cancelled, false)] as [(NiruxCloud.StartReceipt.State, Bool)])
    func aFailureStaysMarkedUntilItIsRead(state: NiruxCloud.StartReceipt.State, marked: Bool) {
        var start = Self.asking()
        _ = start.ask(id: Self.id)
        start.see()
        start.hear(.init(id: Self.id, state: state))
        #expect(start.failedUnseen == marked)
        start.see()
        #expect(!start.failedUnseen)
    }

    @Test func anAnswerReadLateTakesNothingBack() {
        var start = Self.asking()
        _ = start.ask(id: Self.id)
        start.hear(.init(id: UUID(), state: .refused))
        #expect(start.receipt == nil)
        for state in [NiruxCloud.StartReceipt.State.claimed, .queued] { start.hear(.init(id: Self.id, state: state)) }
        #expect(start.receipt?.state == .claimed)
        start.hear(.init(id: Self.id, state: .started, taskId: "task_1"))
        start.hear(.init(id: Self.id, state: .started))
        #expect(start.receipt?.taskId == "task_1")
    }

    @Test func wordsAreOnesTheServerKeeps() {
        #expect(Self.asking(" \u{1B}One\n\ttwo\u{7} \n").words == "One\n\ttwo")
        var start = Self.asking(String(repeating: "é", count: 8_001))
        let long = start.ask(id: Self.id)
        #expect(start.isTooLong && !long)
        start.text = " \n"
        let blank = start.ask(id: Self.id)
        #expect(!blank)
    }

    @Test func notesFromBeforeStartsStillOpen() throws {
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(PhoneNotes())) as? [String: Any])
        saved["start"] = nil
        #expect(try JSONDecoder().decode(PhoneNotes.self, from: JSONSerialization.data(withJSONObject: saved)) == PhoneNotes())
    }

    // MARK: -

    @Test func aServerSaysWhetherItTakesStartsAndShowsAntigravitysThreads() async throws {
        func capabilities(_ body: String) async throws -> NiruxCloudClient.Capabilities {
            try await NiruxCloudClient(server: URL(string: "https://nirux.example.com")!, token: .init(clientID: "id", clientSecret: "secret")) {
                (Data(body.utf8), HTTPURLResponse(url: $0.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }.capabilities()
        }
        let current = try await capabilities(#"{"version":7,"macStartsV1":true,"agyThreadsV1":true,"machinesV1":true}"#)
        #expect(current.macStartsV1 == true && current.agyThreadsV1 == true && current.machinesV1 == true)
        let older = try await capabilities(#"{"version":7}"#)
        #expect(older.macStartsV1 == nil && older.agyThreadsV1 == nil && older.machinesV1 == nil)
        #expect(older.copiedAgents == [])
        #expect(try await capabilities(#"{"version":7,"copiesV1":true}"#).copiedAgents == [.claude])
        #expect(try await capabilities(#"{"version":7,"copiesV1":true,"codexCopiesV1":true,"agyCopiesV1":true}"#).copiedAgents == [.claude, .codex, .agy])
        #expect(try await capabilities(#"{"version":7,"agyCopiesV1":true}"#).copiedAgents == [])
    }
}
