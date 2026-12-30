import Foundation
import NiruxCore
import Testing

struct NiruxCloudTests {
    static let server = URL(string: "https://nirux.example.com")!
    static let token = NiruxCloud.ServiceToken(clientID: "4f2e.access", clientSecret: "s3cr3t")

    @Test func anAddressReadsAsTheServersURL() {
        let read = { NiruxCloud.serverURL($0)?.absoluteString }
        #expect(read("nirux.example.com") == "https://nirux.example.com")
        #expect(read(" HTTPS://Nirux.Example.com/ ") == "https://nirux.example.com")
        #expect(read("https://example.com/nirux/?tab=1#top") == "https://example.com/nirux")
        #expect(read("nirux.example.com/?next=https://app") == "https://nirux.example.com")
        #expect(read("http://localhost:8080") == "http://localhost:8080", "a server run on this Mac")
        #expect(read("http://nirux.example.com") == nil, "the token would cross the network in the clear")
        #expect(read("https://me:pw@nirux.example.com") == nil)
        #expect(read("ftp://nirux.example.com") == nil)
        #expect(read("") == nil && read("https://") == nil)
    }

    @Test(arguments: [
        ("", true), ("facture", true), ("FACTURES studio", true), ("codex mac", true),
        ("Codex online", false), ("cloud", false), ("export claude", false), ("REGLEES", true), ("réglage", false),
    ])
    func aSearchFindsATaskByEachOfItsWords(query: String, found: Bool) throws {
        let task = try JSONDecoder().decode(NiruxCloud.TaskSummary.self, from: Data(#"""
            {"id":"t1","title":"Export des factures réglées","owner":"mac","wanted":"mac","agent":"codex",
             "space":{"id":"s1","name":"Studio","order":0}}
            """#.utf8))
        #expect(task.matches(query) == found)
    }

    @Test func aReadingIsNewsForTheWaitsItLeavesOpen() {
        let entries = { (data: [NiruxCloud.EntryData]) in data.enumerated().map { NiruxCloud.Entry(seq: $0.offset + 3, data: $0.element) } }
        let read = { NiruxCloud.Reading(seq: 2).next(entries($0)).news }
        #expect(read([
            .message(from: .agent, text: "Looking.", answers: nil), .message(from: .agent, text: "Shall I merge?", answers: nil),
            .waitOpened("turn-1")
        ]) == [.turnEnded(message: "Shall I merge?")])
        #expect(read([
            .message(from: .agent, text: "Merged.", answers: nil), .waitOpened("turn-1"),
            .message(from: .user, text: "Deploy", answers: "turn-1"), .waitClosed("turn-1", by: 5),
            .waitOpened("turn-2")
        ]) == [.turnEnded(message: nil)], "turn-1 answered in time; turn-2 said nothing")
        #expect(read([.permissionRequested(wait: "p1", tool: "Bash", summary: "ls"), .permissionAnswered(wait: "p1", allow: true),
                      .waitClosed("p1", by: 4), .permissionRequested(wait: "p2", tool: "Bash", summary: "rm")])
            == [.asksPermission])
        let split = NiruxCloud.Reading(seq: 2).next(entries([.message(from: .agent, text: "Merged.", answers: nil)]))
        #expect(split.news.isEmpty && split.reading == NiruxCloud.Reading(seq: 3, said: "Merged."))
        #expect(split.reading.next([NiruxCloud.Entry(seq: 4, data: .waitOpened("turn-1"))]).news == [.turnEnded(message: "Merged.")],
                "a turn's message read before its end")
        #expect(split.reading.next([]).reading == split.reading)
    }

    // A failed request reads as what to check, credential first.
    @Test func aTaskTitleFitsWhatTheServerTakes() {
        #expect(NiruxCloud.taskTitle(" Fix the tests ") == "Fix the tests")
        #expect(NiruxCloud.taskTitle(" ") == "Untitled task")
        let long = NiruxCloud.taskTitle(String(repeating: "a", count: 199) + "👍🏽 and more")
        #expect(long == String(repeating: "a", count: 199), "never half a character")
        #expect(NiruxCloud.taskTitle(String(repeating: "é", count: 300)).utf16.count == 200)
    }

    @Test func aFailureSaysWhatToCheck() {
        let say = { NiruxCloud.diagnosis(of: $0, server: Self.server) }
        #expect(say(NiruxCloudClient.Failure.signInAsked).contains("Check the Client ID and the Client Secret"))
        #expect(say(NiruxCloudClient.Failure.signInAsked).contains("Service Auth action"))
        #expect(say(NiruxCloudClient.Failure.refused).contains("expired or been revoked"))
        #expect(say(NiruxCloudClient.Failure.answered(status: 404, reason: nil)).contains("no nirux-cloud API at this address"))
        #expect(say(NiruxCloudClient.Failure.answered(status: 404, reason: "task not found")) == "The server answered 404: task not found.")
        #expect(say(NiruxCloudClient.Failure.answered(status: 530, reason: nil)).contains("the tunnel or the server is down"))
        #expect(say(NiruxCloudClient.Failure.answered(status: 409, reason: "not the owner")) == "The server answered 409: not the owner.")
        #expect(say(NiruxCloudClient.Failure.answered(status: 403, reason: "Cloudflare Access refused this request")).contains("NIRUX_MAC_CLIENT_ID"))
        #expect(say(NiruxCloudClient.Failure.unreadable("no id")).hasPrefix("nirux.example.com answered, but not as a nirux-cloud server"))
        #expect(say(NiruxCloudClient.Failure.keyTaken) == "The server holds another entry under this key.")
        #expect(!NiruxCloudClient.Failure.keyTaken.saysTheTaskWasNotTaken)
        #expect(say(URLError(.cannotFindHost)) == "No server answers to nirux.example.com: check the address.")
        #expect(say(URLError(.timedOut)).contains("didn’t answer"))
        #expect(say(URLError(.notConnectedToInternet)) == "This Mac is offline.")
    }

    @Test func everyRequestCarriesTheServiceToken() async throws {
        let sent = Seen()
        let client = NiruxCloudClient(server: Self.server.appending(path: "api"), token: Self.token) { request in
            sent.keep(request)
            return (Data("[]".utf8), Self.answer(200, request.url!))
        }
        #expect(try await client.tasks().isEmpty)
        let request = try #require(sent.requests.first)
        #expect(request.url?.absoluteString == "https://nirux.example.com/api/tasks")
        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 15, "Connect says soon when the server doesn't answer")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "4f2e.access")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "s3cr3t")
    }

    // A task this Mac runs: started once per key, each entry written as the Mac, once per key.
    @Test func aTaskTheMacRunsIsWrittenInTheServersJournal() async throws {
        let sent = Seen()
        let client = NiruxCloudClient(server: Self.server, token: Self.token) { request in
            sent.keep(request)
            let path = request.url!.path
            if path == "/protocol" { return (Data(#"{"version":2}"#.utf8), Self.answer(200, request.url!)) }
            if path == "/tasks" { return (Data(#"{"task":{"id":"task_0000000007"},"entry":{"seq":1}}"#.utf8), Self.answer(201, request.url!)) }
            return (Data(#"{"taskId":"task_0000000007","seq":4,"at":"2026-12-08T10:00:00.000Z","type":"wait.opened","data":{"wait":"w1"}}"#.utf8), Self.answer(200, request.url!))
        }
        let start = try #require(UUID(uuidString: "0B8C5A0E-6A0B-4F0E-9D53-0C1D2E3F4A5B"))
        let entry = try #require(UUID(uuidString: "5D0F1C2B-3A4E-4B6C-8D7E-9F0A1B2C3D4E"))
        #expect(try await client.capabilities().version == 2)
        #expect(try await client.startOnMac(title: "Login", agent: .codex, workspace: .folder, key: start) == "task_0000000007")
        #expect(try await client.append(.waitOpened("w1"), to: "task_0000000007", key: entry) == 4)
        let bodies = try sent.requests.dropFirst().map { request in
            let body = try #require(request.httpBody)
            return try #require(try JSONSerialization.jsonObject(with: body) as? NSDictionary)
        }
        #expect(sent.requests.map(\.url?.path) == ["/protocol", "/tasks", "/tasks/task_0000000007/journal"])
        #expect(bodies == [
            ["title": "Login", "agent": "codex", "workspace": ["kind": "folder"], "owner": "mac", "key": "0b8c5a0e-6a0b-4f0e-9d53-0c1d2e3f4a5b"],
            ["key": "5d0f1c2b-3a4e-4b6c-8d7e-9f0a1b2c3d4e", "from": "mac", "data": ["type": "wait.opened", "data": ["wait": "w1"]]],
        ] as [NSDictionary])
        await #expect(throws: NiruxCloudClient.Failure.keyTaken) {
            try await client.append(.waitOpened("w2"), to: "task_0000000007", key: entry)
        }

        let older = NiruxCloudClient(server: Self.server, token: Self.token) { request in
            request.url!.path == "/tasks"
                ? (Data("[]".utf8), Self.answer(200, request.url!)) : (Data("404 Not Found".utf8), Self.answer(404, request.url!))
        }
        #expect(try await older.capabilities().version == 1, "a server from before it said: no task the Mac runs there")
        let elsewhere = NiruxCloudClient(server: Self.server, token: Self.token) { request in
            (Data("404 Not Found".utf8), Self.answer(404, request.url!))
        }
        await #expect(throws: NiruxCloudClient.Failure.answered(status: 404, reason: nil), "not a nirux-cloud server at all") {
            try await elsewhere.capabilities()
        }
    }

    @Test func presenceDoesNotUpgradeVersionSevenOrChangeTheHandoffList() async throws {
        for (presence, direct) in [(false, false), (true, false), (false, true), (true, true)] {
            let client = NiruxCloudClient(server: Self.server, token: Self.token) { request in
                let url = try #require(request.url)
                let value: String
                if url.path == "/protocol" {
                    let profiles = presence ? #","agentPresence":1"# : ""
                    let messages = direct ? #","directMessagesV1":true"# : ""
                    value = #"{"version":7\#(profiles)\#(messages)}"#
                } else if url.query == "presence=1&away=1", presence {
                    value = #"{"tasks":[{"owner":"new"}],"agents":[{"source":"mac","id":"a","title":"A","space":{"id":"s","name":"S","order":0}}]}"#
                } else {
                    value = "[]"
                }
                return (Data(value.utf8), Self.answer(200, url))
            }
            let capabilities = try await client.capabilities()
            #expect(capabilities.version == 7)
            #expect((capabilities.agentPresence == 1) == presence)
            #expect((capabilities.directMessagesV1 == true) == direct)
            let listing = try await client.phoneListing()
            #expect(listing.complete == !presence)
            #expect(listing.agents.count == (presence ? 1 : 0))
            #expect(try await client.handoffTasks().isEmpty)
            #expect(try await client.taskListing().complete)
        }
    }

    @Test func aListingIsSilentOnceNoMacOfItsAgentsIsHeard() async throws {
        func agent(_ source: String, away: String? = nil) -> String {
            let silence = away.map { #","away":true,"seenAt":"\#($0)""# } ?? ""
            return #"{"source":"\#(source)","id":"a","title":"A","space":{"id":"s","name":"S","order":0}\#(silence)}"#
        }
        func silence(_ body: String) async throws -> NiruxCloudClient.PhoneListing.Silence? {
            try await NiruxCloudClient(server: Self.server, token: Self.token) { (Data(body.utf8), Self.answer(200, $0.url!)) }.phoneListing().silence
        }
        let (early, late) = (agent("b", away: "2026-12-22T13:00:00.000Z"), agent("a", away: "2026-12-23T13:00:00.000Z"))
        #expect(try await silence(#"{"tasks":[],"agents":[],"complete":false}"#) == .agentsMissing)
        for body in [
            "[]", #"{"tasks":[],"agents":[]}"#, #"{"tasks":[],"agents":[{"id":"newer"}]}"#,
            #"{"tasks":[{"owner":"newer"}],"agents":[],"complete":false}"#, #"{"tasks":[{"owner":"newer"}],"agents":[\#(late)]}"#,
            #"{"tasks":[],"agents":[\#(late),\#(agent("c"))],"complete":false}"#
        ] {
            #expect(try await silence(body) == nil)
        }
        guard case .agentsAway(let last)? = try await silence(#"{"tasks":[],"agents":[\#(late),\#(early)]}"#) else {
            return #expect(Bool(false), "both Macs are away")
        }
        #expect(last.source == "a" && last.heardAt == Date(timeIntervalSince1970: 1_798_030_800))
    }

    @Test func theWholeJournalIsReadPageAfterPage() async throws {
        let sent = Seen()
        let client = NiruxCloudClient(server: Self.server, token: Self.token) { request in
            sent.keep(request)
            let pages = ["after=0": Array(1...300), "after=300": [301, 302]]
            let page = (pages[request.url?.query ?? ""] ?? []).map {
                #"{"seq":\#($0),"type":"wait.opened","data":{"wait":"w\#($0)"}}"#
            }
            return (Data("[\(page.joined(separator: ","))]".utf8), Self.answer(200, request.url!))
        }
        #expect(try await client.wholeJournal("task_0000000007").map(\.seq) == Array(1...302))
        #expect(sent.requests.map(\.url?.query) == ["after=0", "after=300", "after=302"], "whatever a page holds")
    }

    /// GET /tasks as nirux-cloud's API (b1e64f8) answered it, with a status
    /// it doesn't have yet, and a task this Nirux can't read, left out.
    @Test func theTaskListReadsAsTheAPIWritesIt() async throws {
        let listed = """
        [{"id":"task_b186c8b8442a43b486655fe3a02829d5","tenantId":"ten_devtenant0001","title":"Fix the login page",\
        "agent":"claude","workspace":{"kind":"repository","url":"https://github.com/acme/web.git",\
        "branch":"nirux/online/fix-login"},"createdAt":"2026-11-29T00:19:01.552Z","status":"needs-you","owner":"cloud",\
        "wanted":"mac"},{"id":"task_818d5fa22e334e50b5e213fbf7699ab5","tenantId":"ten_devtenant0001",\
        "title":"Market study","agent":"claude","workspace":{"kind":"folder"},"createdAt":"2026-11-29T00:19:01.546Z",\
        "status":"archived","owner":"cloud","wanted":"cloud"},\
        {"id":"task_0000000003","title":"From a newer server","owner":"moon","wanted":"cloud"}]
        """
        let client = NiruxCloudClient(server: Self.server, token: Self.token) { (Data(listed.utf8), Self.answer(200, $0.url!)) }
        let tasks = try await client.tasks()
        #expect(tasks.map(\.title) == ["Fix the login page", "Market study"])
        #expect(tasks.first?.id == "task_b186c8b8442a43b486655fe3a02829d5")
        #expect(tasks.first.map { [$0.owner, $0.wanted] } == [.cloud, .mac])
    }

    @Test func aRefusalSaysWhoRefused() async {
        let answers: [(Int, String?, String, NiruxCloudClient.Failure)] = [
            (302, AccessSignIn.signIn.absoluteString, "", .signInAsked),
            (302, "https://nirux.example.com/cdn-cgi/access/login", "", .signInAsked),
            (301, "https://nirux.example.com/tasks/", "", .answered(status: 301, reason: nil)),
            (403, nil, "Forbidden", .refused),
            (403, nil, #"{"error":"tenant suspended"}"#, .answered(status: 403, reason: "tenant suspended")),
            (409, nil, #"{"error":"not the owner"}"#, .answered(status: 409, reason: "not the owner")),
            (409, nil, #"{"error":"its words","reason":"no-copy"}"#, .turnedDown(.noCopy, "its words")),
            (409, nil, #"{"error":"its words","reason":"one of later"}"#, .answered(status: 409, reason: "its words")),
            (502, nil, "Bad gateway", .answered(status: 502, reason: nil))
        ]
        for (status, location, body, failure) in answers {
            let client = NiruxCloudClient(server: Self.server, token: Self.token) {
                (Data(body.utf8), Self.answer(status, $0.url!, headers: location.map { ["Location": $0] } ?? [:]))
            }
            await #expect(throws: failure) { try await client.tasks() }
        }
        let unreadable = NiruxCloudClient(server: Self.server, token: Self.token) { (Data(#"{"tasks":[]}"#.utf8), Self.answer(200, $0.url!)) }
        await #expect {
            try await unreadable.tasks()
        } throws: { error in
            guard case .unreadable(let reason) = error as? NiruxCloudClient.Failure else { return false }
            return !reason.isEmpty
        }
        let notHTTP = NiruxCloudClient(server: Self.server, token: Self.token) {
            (Data("[]".utf8), URLResponse(url: $0.url!, mimeType: nil, expectedContentLength: 2, textEncodingName: nil))
        }
        await #expect(throws: NiruxCloudClient.Failure.notHTTP) { try await notHTTP.tasks() }
    }

    @Test func aGatewayTimeoutLeavesImportOwnershipUndecided() {
        #expect(!NiruxCloudClient.Failure.answered(status: 408, reason: "timeout").saysTheTaskWasNotTaken)
        #expect(!NiruxCloudClient.Failure.answered(status: 502, reason: nil).saysTheTaskWasNotTaken)
        #expect(NiruxCloudClient.Failure.answered(status: 400, reason: "invalid import").saysTheTaskWasNotTaken)
    }

    /// Access sends a token it doesn't let in to its sign-in page.
    @Test func theNetworkNeverFollowsAccessToItsSignInPage() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AccessSignIn.self]
        let client = NiruxCloudClient(
            server: Self.server, token: Self.token, transport: NiruxCloudClient.transport(over: URLSession(configuration: configuration))
        )
        await #expect(throws: NiruxCloudClient.Failure.signInAsked) { try await client.tasks() }
    }

    /// Access sets a CF_Authorization cookie for a token it lets in, which
    /// would let the next token in whatever it is; a cached GET would too.
    @Test func theNetworkKeepsNoCookieOrCache() {
        let configuration = NiruxCloudClient.stateless
        #expect(configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies)
        #expect(configuration.urlCache == nil && configuration.urlCredentialStorage == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    /// Send online and Resume here, in the shapes nirux-cloud's API (b1e64f8)
    /// reads and answers.
    @Test func aTaskChangesHandsThroughImportRequestAndSession() async throws {
        let sent = Seen()
        let session = NiruxCloud.Session(id: "a1b2", transcript: "{}\n", memory: ["MEMORY.md": "- note"], archive: nil)
        let answers = [
            "tasks/import": #"{"task":{"id":"task_0000000009","title":"Fix login"},"entry":{"seq":1}}"#,
            "tasks/task_0000000009/request": #"{"seq":4,"type":"owner.requested","data":{"side":"mac"}}"#,
            "tasks/task_0000000009/session": #"{"session":{"id":"a1b2","transcript":"{}\n","memory":{"MEMORY.md":"- note"}}}"#
        ]
        let client = NiruxCloudClient(server: Self.server, token: Self.token) { request in
            sent.keep(request)
            let path = String(request.url!.path.dropFirst())
            return (Data(answers[path, default: "{}"].utf8), Self.answer(200, request.url!))
        }
        let imported = NiruxCloud.ImportTask(
            title: "Fix login", workspace: .repository(url: "https://github.com/acme/web.git", branch: "nirux/online/fix-login"), session: session
        )
        #expect(try await client.importTask(imported) == "task_0000000009")
        #expect(try await client.request("task_0000000009", side: .mac) == 4)
        #expect(try await client.session("task_0000000009", side: .mac) == session)

        let requests = sent.requests
        #expect(requests.map { "\($0.httpMethod ?? "") \($0.url!.path)\($0.url!.query.map { "?" + $0 } ?? "")" } == [
            "POST /tasks/import", "POST /tasks/task_0000000009/request", "GET /tasks/task_0000000009/session?side=mac"
        ])
        let bodies = try requests.prefix(2).map { try JSONSerialization.jsonObject(with: #require($0.httpBody)) as? NSDictionary }
        #expect(bodies.first == [
            "title": "Fix login", "agent": "claude",
            "workspace": ["kind": "repository", "url": "https://github.com/acme/web.git", "branch": "nirux/online/fix-login"],
            "session": ["id": "a1b2", "transcript": "{}\n", "memory": ["MEMORY.md": "- note"]]
        ] as NSDictionary)
        #expect(bodies.last == ["side": "mac"] as NSDictionary)
        #expect(requests.first?.value(forHTTPHeaderField: "Content-Type") == "application/json")
    }

    static func answer(_ status: Int, _ url: URL, headers: [String: String] = [:]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { kept } }
    func keep(_ request: URLRequest) { lock.withLock { kept.append(request) } }
}

/// Access's answer to a token no policy lets in: a redirect to its sign-in
/// page, which answers 200.
private final class AccessSignIn: URLProtocol, @unchecked Sendable {
    static let signIn = URL(string: "https://acme.cloudflareaccess.com/cdn-cgi/access/login/nirux.example.com")!

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        if url.host == Self.signIn.host {
            client.urlProtocol(self, didReceive: NiruxCloudTests.answer(200, url), cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data("<html>Sign in</html>".utf8))
        } else {
            let redirect = HTTPURLResponse(url: url, statusCode: 302, httpVersion: nil, headerFields: ["Location": Self.signIn.absoluteString])!
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: Self.signIn), redirectResponse: redirect)
            client.urlProtocol(self, didReceive: redirect, cacheStoragePolicy: .notAllowed)
        }
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
