import CryptoKit
import Foundation
import Testing
@testable import NiruxCore

/// The phone's side of pairing and signing in, against a server that answers from a script.
struct NiruxCloudPhoneTests {
    static let pairing = NiruxCloud.PairingCode(
        server: URL(string: "https://cloud.example.com")!, device: "dev_0000000003", secret: Data(repeating: 9, count: 32).base64URL,
        token: NiruxCloud.ServiceToken(clientID: "phones.access", clientSecret: "ph0nes")
    )
    static let token = #"{"token":"t1","expiresAt":"2026-12-10T11:00:00.000Z"}"#
    static let tokenNow = Date(timeIntervalSince1970: 1_796_896_800) // 2026-12-10T10:00:00Z
    static let key = try! P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 1, count: 32))
    static let code = NiruxCloud.Pairing.code(publicKey: key.point)

    static func claim(_ state: String = "claimed", code: String = code) -> Script.Answer {
        .ok(#"{"state":"\#(state)","code":"\#(code)"}"#)
    }

    /// Failed asks are asked again, the first claim too; the pairing ends at Allow, before any sign-in.
    @Test func aPairingWaitsForTheMac() async throws {
        let server = Script(["claim": [.status(503), Self.claim(), .status(429), .status(408), Self.claim(), Self.claim("approved")]])
        let (codes, end) = try await Self.pair(server)
        #expect(codes == [Self.code] && end == .allowed)
        #expect(server.asked == ["claim", "claim", "claim", "claim", "claim", "claim"])
    }

    @Test(arguments: [("denied", NiruxCloud.PhonePairing.denied), ("expired", .expired), ("revoked", .expired)])
    func aPairingEndsAsTheServerSays(state: String, last: NiruxCloud.PhonePairing) async throws {
        let server = Script(["claim": [Self.claim(), Self.claim(state)]])
        let (codes, end) = try await Self.pair(server)
        #expect(codes == [Self.code] && end == last)
    }

    @Test func aRefusalWhileWaitingEndsThePairing() async throws {
        let server = Script(["claim": [Self.claim(), .status(403, #"{"error":"no"}"#)]])
        await #expect(throws: NiruxCloudClient.Failure.answered(status: 403, reason: "no")) { try await Self.pair(server) }
    }

    @Test func passingFailuresStopAfterTheirTries() async throws {
        let server = Script(["claim": [Self.claim(), .status(502), .status(502), Self.claim("approved")]])
        await #expect(throws: NiruxCloudClient.Failure.answered(status: 502, reason: nil)) { try await Self.pair(server, tries: 2) }
        #expect(server.asked.count == 3)
    }

    /// A code scanned after it ran out, or a pairing the server no longer
    /// has, ends as expired rather than as an error.
    @Test(arguments: [(409, "this code has expired"), (404, "device not found")])
    func aCodeThatRanOutEndsAsExpired(status: Int, reason: String) async throws {
        let server = Script(["claim": [.status(status, #"{"error":"\#(reason)"}"#)]])
        let (codes, end) = try await Self.pair(server)
        #expect(codes.isEmpty && end == .expired)
    }

    /// Once the Mac shows the code, the phone going offline for a moment
    /// keeps the pairing: the claim still waits there.
    @Test func aClaimShownOutlivesTheNetworkGoingAway() async throws {
        let server = Script(["claim": [Self.claim(), .cut(.notConnectedToInternet), .cut(.cannotFindHost), Self.claim("approved")]])
        let (codes, end) = try await Self.pair(server)
        #expect(codes == [Self.code] && end == .allowed)
    }

    /// Before the claim, a connection cut is asked again; a server that can't
    /// be found, or a phone offline, says so at once.
    @Test func onlyACutConnectionIsAskedAgain() async throws {
        let cut = Script(["claim": [.cut(.networkConnectionLost), .cut(.timedOut), Self.claim("approved")]])
        #expect(try await Self.pair(cut).end == .allowed)
        for lasting in [URLError.Code.cannotFindHost, .notConnectedToInternet, .secureConnectionFailed] {
            let server = Script(["claim": [.cut(lasting), Self.claim("approved")]])
            await #expect(throws: URLError(lasting)) { try await Self.pair(server) }
            #expect(server.asked == ["claim"])
        }
    }

    /// A phone has no Mac to check and no token to type: it says so in its own
    /// words, and while it pairs, a token refused is the one the code carried.
    @Test func aPhoneSaysWhatFailedInItsOwnWords() {
        let server = Self.pairing.server
        #expect(NiruxCloud.phoneDiagnosis(of: URLError(.notConnectedToInternet), server: server) == "This iPhone is offline.")
        let token: [NiruxCloudClient.Failure] = [.signInAsked, .refused, .answered(status: 403, reason: "Cloudflare Access refused this request")]
        #expect(token.allSatisfy { NiruxCloud.phoneDiagnosis(of: $0, server: server).hasSuffix("then pair this iPhone again.") })
        #expect(token.allSatisfy { NiruxCloud.pairingDiagnosis(of: $0, server: server).hasSuffix("then show a new code.") })
        let lost = URLError(.cannotFindHost)
        #expect(NiruxCloud.phoneDiagnosis(of: lost, server: server) == NiruxCloud.diagnosis(of: lost, server: server))
        #expect(NiruxCloud.pairingDiagnosis(of: lost, server: server) == NiruxCloud.phoneDiagnosis(of: lost, server: server))
    }

    /// The phone shows the code of its own key: a server answering for another key ends the pairing.
    @Test func aCodeForAnotherKeyEndsThePairing() async throws {
        let server = Script(["claim": [Self.claim(code: Self.code == "000000" ? "000001" : "000000")]])
        await #expect(throws: NiruxCloudClient.Failure.unreadable("the server’s code is not this iPhone’s")) { try await Self.pair(server) }
    }

    /// A list reads its tasks' journals at once: they share one sign-in.
    @Test func callsMadeAtOnceShareOneSignIn() async throws {
        let server = Script([
            "tasks": Array(repeating: .ok("[]"), count: 5),
            "challenge": [.ok(#"{"challenge":"c1","expiresAt":"x"}"#)], "token": [.ok(Self.token)]
        ])
        let link = PhoneLink(NiruxCloud.PairedPhone(Self.pairing), key: Self.key, token: nil, transport: server.answer) { Self.tokenNow }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<5 { group.addTask { _ = try await link.call { try await $0.tasks() } } }
            try await group.waitForAll()
        }
        #expect(server.asked.filter { $0 != "tasks" } == ["challenge", "token"])
    }

    /// A call cancelled while it signs in leaves the calls waiting on it to sign in themselves.
    @Test func aCancelledSignInFailsNoOtherCall() async throws {
        let server = Script(["tasks": [.ok("[]")], "challenge": [.ok(#"{"challenge":"c1","expiresAt":"x"}"#)], "token": [.ok(Self.token)]])
        let stall = Stall()
        let link = PhoneLink(NiruxCloud.PairedPhone(Self.pairing), key: Self.key, token: nil, transport: { request in
            if request.url!.lastPathComponent == "challenge", await stall.take() { try await Task.sleep(for: .seconds(600)) }
            return try await server.answer(request)
        }) { Self.tokenNow }
        let leader = Task { try await link.call { try await $0.tasks() } }
        while await !stall.taken { await Task.yield() }
        let follower = Task { try await link.call { try await $0.tasks() } }
        while await link.waiting?.count != 1 { await Task.yield() }
        leader.cancel()
        _ = try await follower.value
        #expect(server.asked == ["challenge", "token", "tasks"])
        await #expect(throws: CancellationError.self) { try await leader.value }
    }

    @Test func anExpiredThreadGestureDoesNotCancelANotificationWaitingForSignIn() async throws {
        let challenge = Script.Answer.ok(#"{"challenge":"c1","expiresAt":"x"}"#)
        let server = Script([
            "challenge": [challenge, challenge], "token": [.ok(Self.token)],
            "tasks": [.ok(#"[{"id":"task_0000000001","title":"Test","owner":"cloud","wanted":"cloud"}]"#)],
            "journal": [.ok(NiruxCloudRingTests.journal), .ok("[]"), .ok("[]")],
            "commands": [.ok(#"{"seq":8,"type":"message","data":{"from":"user","text":"yes","answers":"w1"}}"#)]
        ])
        let link = PhoneLink(.init(Self.pairing), key: Self.key, transport: server.answer) { Self.tokenNow }
        var pairs = PhonePairings()
        try pairs.add(.init(phone: link.phone, keyData: Data(), key: Self.key))
        let ring = try #require(pairs.ring(["pairing": link.pairingID, "taskId": "task_0000000001", "wait": "w1"]))
        let gesture = Stall()
        let leader = Task {
            try await link.call(checking: {
                if await gesture.take() { return }
                while await link.waiting?.isEmpty == true { await Task.yield() }
                throw CancellationError()
            }) { try await $0.tasks() }
        }
        while await !gesture.taken { await Task.yield() }
        let sent = try await link.answer(.message("yes", answers: "w1"), ring: ring, current: { true })
        #expect(sent == .sent)
        await #expect(throws: CancellationError.self) { try await leader.value }
        #expect(server.asked == ["challenge", "challenge", "token", "tasks", "journal", "journal", "commands", "journal"])
    }

    @Test func aSlowSignInAsksForANewChallenge() async throws {
        let server = Script([
            "tasks": [.ok("[]")],
            "challenge": [.ok(#"{"challenge":"c1","expiresAt":"x"}"#), .ok(#"{"challenge":"c2","expiresAt":"x"}"#)],
            "token": [.status(409, #"{"error":"this challenge is used or expired"}"#), .ok(Self.token)]
        ])
        let link = PhoneLink(NiruxCloud.PairedPhone(Self.pairing), key: Self.key, token: nil, transport: server.answer) { Self.tokenNow }
        _ = try await link.call { try await $0.tasks() }
        #expect(server.asked == ["challenge", "token", "challenge", "token", "tasks"])
    }

    /// Only the server's own words forget a pairing: never a slow sign-in or a 404 from what stands in front of it.
    @Test(arguments: [
        (409, "this device is not allowed", true), (404, "device not found", true),
        (409, "this device is already removed, denied or expired", true),
        (409, "this challenge is used or expired", false), (404, nil, false), (409, nil, false)
    ])
    func thePhoneIsGoneOnlyWhenTheServerSaysSo(status: Int, reason: String?, gone: Bool) {
        #expect(NiruxCloudClient.Failure.answered(status: status, reason: reason).saysThePhoneIsGone == gone)
    }

    @Test func aLinkSignsInOnlyWhenItsTokenRunsOutOrIsRefused() async throws {
        let server = Script([
            "tasks": [.ok("[]"), .status(401, #"{"error":"sign this device in again"}"#), .ok("[]"), .ok("[]")],
            "challenge": [.ok(#"{"challenge":"c1","expiresAt":"x"}"#), .ok(#"{"challenge":"c2","expiresAt":"x"}"#)],
            "token": [.ok(#"{"token":"t2","expiresAt":"2026-12-10T10:00:30.000Z"}"#), .ok(#"{"token":"t3","expiresAt":"2026-12-10T11:00:00.000Z"}"#)]
        ])
        let fresh = NiruxCloud.DeviceToken(token: "t1", expiresAt: "2026-12-10T11:00:00.000Z")
        let link = PhoneLink(NiruxCloud.PairedPhone(Self.pairing), key: P256.Signing.PrivateKey(), token: fresh, transport: server.answer) {
            Self.tokenNow
        }
        _ = try await link.call { try await $0.tasks() }
        _ = try await link.call { try await $0.tasks() }
        _ = try await link.call { try await $0.tasks() }
        #expect(server.asked == ["tasks", "tasks", "challenge", "token", "tasks", "challenge", "token", "tasks"])
        #expect(server.bearers == ["t1", "t1", nil, nil, "t2", nil, nil, "t3"])
    }

    static func pair(_ server: Script, tries: Int = 150) async throws -> (codes: [String], end: NiruxCloud.PhonePairing) {
        let client = NiruxCloudClient(server: pairing.server, token: pairing.token, transport: server.answer)
        let shown = Shown()
        let end = try await client.pair(pairing, key: key, name: "iPhone", every: .zero, tries: tries) {
            await shown.add($0)
        }
        return (await shown.codes, end)
    }
}

/// Holds the first request it is asked about.
private actor Stall {
    private(set) var taken = false

    func take() -> Bool {
        defer { taken = true }
        return !taken
    }
}

private actor Shown {
    private(set) var codes: [String] = []
    func add(_ code: String) { codes.append(code) }
}

/// Answers each route's requests in turn, and keeps what was asked.
final class Script: @unchecked Sendable {
    enum Answer { case ok(String), status(Int, String = "{}"), cut(URLError.Code) }
    private let lock = NSLock()
    private var left: [String: [Answer]]
    private(set) var asked: [String] = []
    private(set) var bearers: [String?] = []

    init(_ answers: [String: [Answer]]) { left = answers }

    var answer: NiruxCloudClient.Transport {
        { [self] request in
            let route = request.url!.lastPathComponent
            let answer = lock.withLock {
                asked.append(route)
                bearers.append(request.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) })
                return left[route]?.isEmpty == false ? left[route]!.removeFirst() : .status(500)
            }
            let (status, body) = switch answer {
            case .ok(let body): (200, body)
            case .status(let status, let body): (status, body)
            case .cut(let code): throw URLError(code)
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
        }
    }
}
