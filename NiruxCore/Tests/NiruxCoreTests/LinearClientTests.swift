import Foundation
import NiruxCore
import Testing

/// The client against answers in Linear's shapes; nothing reaches Linear.
struct LinearClientTests {
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var sent: [URLRequest] = []

        var all: [URLRequest] { lock.withLock { sent } }
        func note(_ request: URLRequest) { lock.withLock { sent.append(request) } }
        func body(_ index: Int) throws -> [String: Any] {
            let body = try #require(all[index].httpBody)
            return try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        }
    }

    private let requests = Requests()

    private func client(status: Int = 200, headers: [String: String] = [:], _ answer: @escaping @Sendable (Int) -> String) -> LinearClient {
        LinearClient(key: "lin_api_made_up", transport: { [requests] request in
            requests.note(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
            return (Data(answer(requests.all.count).utf8), response)
        })
    }

    private static func issue(_ id: String, _ key: String, more: String = "") -> String {
        #"{"id":"\#(id)","identifier":"\#(key)","url":"https://linear.app/demo/issue/\#(key)/pair","title":"Pair","#
            + #""state":{"id":"s1","name":"In Progress"},"team":{"id":"t1","name":"Demo"},"assignee":{"displayName":"Ana"},"archivedAt":null,"trashed":null\#(more)}"#
    }

    @Test func aKeySaysWhichWorkspaceItOpens() async throws {
        let account = try await client { _ in
            #"{"data":{"viewer":{"name":"Ana Martin"},"organization":{"name":"Demo","urlKey":"demo"}}}"#
        }.account()
        #expect([account.workspace, account.name, account.user] == ["demo", "Demo", "Ana Martin"])
        let request = try #require(requests.all.first)
        #expect(request.url?.absoluteString == "https://api.linear.app/graphql" && request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "lin_api_made_up", "a personal key goes without Bearer")
    }

    @Test func anIssueIsFoundByItsKeyThenReadByItsId() async throws {
        let one = try await client { _ in #"{"data":{"issue":\#(Self.issue("a1", "DEM-12"))}}"# }.issue("DEM-12")
        #expect(one.id == "a1" && one.identifier == "DEM-12" && one.facts == ["In Progress", "Ana"])
        #expect(try requests.body(0)["variables"] as? [String: String] == ["id": "DEM-12"])

        let ids = (0..<130).map { "id-\($0)" }
        let read = try await client { _ in #"{"data":{"issues":{"nodes":[\#(Self.issue("a1", "OPS-4"))]}}}"# }.issues(ids)
        #expect(read.map(\.identifier) == ["OPS-4", "OPS-4"], "one answer a page")
        let pages = try [1, 2].map { index -> [String] in
            let variables = try requests.body(index)["variables"] as? [String: Any]
            return try #require(((variables?["filter"] as? [String: Any])?["id"] as? [String: Any])?["in"] as? [String])
        }
        #expect(pages.map(\.count) == [100, 30] && pages.flatMap { $0 } == ids)
        #expect(try requests.body(1)["query"] as? String == requests.body(2)["query"] as? String)
        #expect(try await client { _ in "" }.issues([]).isEmpty && requests.all.count == 3, "nothing to ask")
        for index in requests.all.indices { #expect((try requests.body(index)["query"] as? String)?.hasPrefix("query") == true) }
    }

    @Test func theOnlyWriteSetsAStatus() async throws {
        let set = try await client { _ in #"{"data":{"issueUpdate":{"issue":\#(Self.issue("a1", "DEM-12"))}}}"# }.set(status: "s1", onIssue: "a1")
        #expect(set.id == "a1" && set.state == .init(id: "s1", name: "In Progress"))
        let body = try requests.body(0)
        #expect((body["query"] as? String)?.hasPrefix("mutation($id: String!, $status: String!) { issueUpdate(id: $id, input: { stateId: $status })") == true)
        #expect(body["variables"] as? [String: String] == ["id": "a1", "status": "s1"])
    }

    @Test func aTeamsStatusesComeInTheOrderOfItsWorkflow() async throws {
        func status(_ name: String, _ type: String, _ position: Double) -> String {
            #"{"id":"\#(name)","name":"\#(name)","type":"\#(type)","position":\#(position)}"#
        }
        let nodes = [
            status("Done", "completed", 1), status("In Review", "started", 1002), status("Odd", "new", 0), status("Todo", "unstarted", 9),
            status("In Progress", "started", 2), status("Shipped", "completed", 3)
        ].joined(separator: ",")
        let statuses = try await client { _ in #"{"data":{"team":{"states":{"nodes":[\#(nodes)]}}}}"# }.statuses(ofTeam: "t1")
        #expect(statuses.map(\.name) == ["Todo", "In Progress", "In Review", "Done", "Shipped", "Odd"])
        #expect(LinearSync.suggestion(among: statuses).mapValues(\.name) == [.build: "In Progress", .proof: "In Review", .delivered: "Done"])
        #expect(LinearSync.suggestion(among: statuses.filter { $0.name == "In Progress" }).keys.map(\.rawValue) == ["build"])
        #expect(try requests.body(0)["variables"] as? [String: String] == ["id": "t1"])
    }

    @Test func anArchivedOrTrashedIssueSaysSo() throws {
        func facts(_ json: String) throws -> [String] { try JSONDecoder().decode(LinearIssue.self, from: Data(json.utf8)).facts }
        let archived = Self.issue("a1", "DEM-12").replacingOccurrences(of: #""archivedAt":null"#, with: #""archivedAt":"2026-12-01T10:00:00.000Z""#)
        #expect(try facts(archived) == ["In Progress", "Ana", "archived"])
        #expect(try facts(archived.replacingOccurrences(of: #""trashed":null"#, with: #""trashed":true"#)).last == "in Linear’s trash")
        #expect(try facts(Self.issue("a1", "DEM-12").replacingOccurrences(of: #"{"displayName":"Ana"}"#, with: "null")) == ["In Progress"])
    }

    @Test func aRefusalIsToldFromAnErrorWhateverItsStatus() async throws {
        func failure(status: Int = 200, headers: [String: String] = [:], _ answer: String) async -> LinearClient.Failure? {
            do {
                _ = try await client(status: status, headers: headers) { _ in answer }.account()
                return nil
            } catch { return error as? LinearClient.Failure }
        }
        @Sendable func error(_ message: String, _ extensions: String) -> String { #"{"data":null,"errors":[{"message":"\#(message)","extensions":{\#(extensions)}}]}"# }
        #expect(await failure(error("Authentication required", #""type":"authentication error","code":"AUTHENTICATION_ERROR""#)) == .keyRefused)
        #expect(await failure(status: 401, "") == .keyRefused)
        #expect(await failure(status: 403, error("Not allowed", #""type":"forbidden""#)) == .forbidden)
        #expect(await failure(status: 403, "") == .unavailable(status: 403), "a proxy's, for one")
        let now = "Wed, 16 Dec 2026 10:00:00 GMT"
        func wait(_ header: String, date: String? = now) async -> LinearClient.Failure? {
            await failure(status: 429, headers: ["Retry-After": header].merging(date.map { ["Date": $0] } ?? [:]) { $1 }, "")
        }
        for (header, seconds) in [
            ("90", 90.0), (" 5400 ", 5400), ("0", 0), ("Wed, 16 Dec 2026 11:30:00 GMT", 5400), ("Tue, 15 Dec 2026 10:00:00 GMT", 0)
        ] {
            #expect(await wait(header) == .rateLimited(retryAfter: seconds), "\(header)")
        }
        #expect(await wait("Wed, 16 Dec 2026 11:30:00 GMT", date: nil) == .rateLimited(retryAfter: nil))
        for header in ["", "soon", "-5", "1e3", "nan", "0x10", String(repeating: "9", count: 400)] {
            #expect(await wait(header) == .rateLimited(retryAfter: nil), "\(header)")
        }
        #expect(await failure(status: 400, error("Slow down", #""code":"RATELIMITED""#)) == .rateLimited(retryAfter: nil))
        #expect(await failure(status: 400, error("Entity not found: Issue", #""code":"INPUT_ERROR""#)) == .notFound)
        #expect(await failure(error("Boom", #""userPresentableMessage":"Try later""#)) == .answered("Try later"))
        #expect(await failure(#"{"data":{"viewer":{"name":"Ana"}},"errors":[{"message":"Half"}]}"#) == .answered("Half"), "half an answer is none")
        #expect(await failure(status: 503, error("Down", "")) == .unavailable(status: 503))
        #expect(await failure(status: 302, "") == .unavailable(status: 302))
        #expect(await failure("<html>") == .unreadable)
    }

    @Test func whatLinearSaidIsKeptAndAnUnreadableCopyStartsOver() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("linear-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(LinearReadings(contentsOf: url) == LinearReadings())
        var readings = LinearReadings()
        let issue = try JSONDecoder().decode(LinearIssue.self, from: Data(Self.issue("a1", "DEM-12").utf8))
        readings.issues["a1"] = .init(issue: issue, date: Date(timeIntervalSince1970: 5), access: "one")
        try readings.write(to: url)
        #expect(LinearReadings(contentsOf: url) == readings)
        try Data("{".utf8).write(to: url)
        #expect(LinearReadings(contentsOf: url) == LinearReadings())
    }
}
