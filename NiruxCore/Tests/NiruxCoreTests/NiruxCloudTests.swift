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
        #expect(read("http://localhost:8080") == "http://localhost:8080", "a server run on this Mac")
        #expect(read("http://nirux.example.com") == nil, "the token would cross the network in the clear")
        #expect(read("https://me:pw@nirux.example.com") == nil)
        #expect(read("ftp://nirux.example.com") == nil)
        #expect(read("") == nil && read("https://") == nil)
    }

    @Test func everyRequestCarriesTheServiceToken() async throws {
        let sent = Sent()
        let client = NiruxCloudClient(server: Self.server.appending(path: "api"), token: Self.token) { request in
            await sent.keep(request)
            return (Data("[]".utf8), Self.answer(200, request.url!))
        }
        #expect(try await client.tasks().isEmpty)
        let request = try #require(await sent.requests.first)
        #expect(request.url?.absoluteString == "https://nirux.example.com/api/tasks")
        #expect(request.httpMethod == "GET")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == "4f2e.access")
        #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == "s3cr3t")
    }

    /// GET /tasks as nirux-cloud's API (b1e64f8) answered it.
    @Test func theTaskListReadsAsTheAPIWritesIt() async throws {
        let listed = """
        [{"id":"task_b186c8b8442a43b486655fe3a02829d5","tenantId":"ten_devtenant0001","title":"Fix the login page",\
        "agent":"claude","workspace":{"kind":"repository","url":"https://github.com/acme/web.git",\
        "branch":"nirux/online/fix-login"},"createdAt":"2026-11-29T00:19:01.552Z","status":"needs-you","owner":"cloud",\
        "wanted":"mac"},{"id":"task_818d5fa22e334e50b5e213fbf7699ab5","tenantId":"ten_devtenant0001",\
        "title":"Market study","agent":"claude","workspace":{"kind":"folder"},"createdAt":"2026-11-29T00:19:01.546Z",\
        "status":"idle","owner":"cloud","wanted":"cloud"}]
        """
        let client = NiruxCloudClient(server: Self.server, token: Self.token) { (Data(listed.utf8), Self.answer(200, $0.url!)) }
        let tasks = try await client.tasks()
        #expect(tasks.map(\.title) == ["Fix the login page", "Market study"])
        #expect(tasks.first?.id == "task_b186c8b8442a43b486655fe3a02829d5")
        #expect(tasks.first.map { [$0.status == .needsYou, $0.owner == .cloud, $0.wanted == .mac] } == [true, true, true])
    }

    @Test func aRefusalSaysWhoRefused() async {
        let answers: [(Int, String, NiruxCloudClient.Failure)] = [
            (302, "", .signInAsked),
            (403, "Forbidden", .refused),
            (409, #"{"error":"not the owner"}"#, .answered(status: 409, reason: "not the owner")),
            (502, "Bad gateway", .answered(status: 502, reason: nil)),
            (200, "<html>Sign in</html>", .unreadable)
        ]
        for (status, body, failure) in answers {
            let client = NiruxCloudClient(server: Self.server, token: Self.token) { (Data(body.utf8), Self.answer(status, $0.url!)) }
            await #expect(throws: failure) { try await client.tasks() }
        }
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

    static func answer(_ status: Int, _ url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    }
}

private actor Sent {
    var requests: [URLRequest] = []
    func keep(_ request: URLRequest) { requests.append(request) }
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
