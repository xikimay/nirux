import Foundation

/// The API of a nirux-cloud server, through Cloudflare Access.
public struct NiruxCloudClient: Sendable {
    /// Sends a request and hands back the answer as it came.
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public let server: URL
    private let token: NiruxCloud.ServiceToken
    private let transport: Transport

    public init(server: URL, token: NiruxCloud.ServiceToken, transport: @escaping Transport = NiruxCloudClient.network) {
        self.server = server
        self.token = token
        self.transport = transport
    }

    public func tasks() async throws -> [NiruxCloud.TaskSummary] {
        try await send("GET", "tasks")
    }

    /// The new task's id on the server.
    public func importTask(_ task: NiruxCloud.ImportTask) async throws -> String {
        struct Created: Decodable {
            struct Task: Decodable { let id: String }
            let task: Task
        }
        let created: Created = try await send("POST", "tasks/import", body: task)
        return created.task.id
    }

    /// Asks for the task: its owner stops its agent, then hands it over.
    public func request(_ taskID: String, side: NiruxCloud.Side) async throws {
        struct Recorded: Decodable {}
        let _: Recorded = try await send("POST", "tasks/\(taskID)/request", body: ["side": side])
    }

    /// The conversation `side` holds once the task is its own; the server
    /// answers 409 before.
    public func session(_ taskID: String, side: NiruxCloud.Side) async throws -> NiruxCloud.Session? {
        struct Held: Decodable { let session: NiruxCloud.Session? }
        let held: Held = try await send("GET", "tasks/\(taskID)/session", query: [URLQueryItem(name: "side", value: side.rawValue)])
        return held.session
    }

    private func send<Answer: Decodable>(
        _ method: String, _ path: String, query: [URLQueryItem] = [], body: (any Encodable)? = nil
    ) async throws -> Answer {
        let url = server.appending(path: path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query))
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONEncoder().encode(body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue(token.clientID, forHTTPHeaderField: "CF-Access-Client-Id")
        request.setValue(token.clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        let (data, response) = try await transport(request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw Failure(status: status, location: http?.value(forHTTPHeaderField: "Location"), body: data)
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { throw Failure.unreadable }
        return answer
    }

    public enum Failure: LocalizedError, Equatable {
        /// Access sent its sign-in page: no Service Auth policy of the
        /// server's application lets the token in.
        case signInAsked
        /// Access refused the token, saying nothing the API would.
        case refused
        /// The API turned the request down, with its reason when it gave one.
        case answered(status: Int, reason: String?)
        /// Not an answer of nirux-cloud's API.
        case unreadable

        init(status: Int, location: String?, body: Data) {
            struct Reason: Decodable { let error: String }
            let reason = (try? JSONDecoder().decode(Reason.self, from: body))?.error
            let signIn = location.flatMap(URL.init(string:)).map {
                $0.host?.hasSuffix(".cloudflareaccess.com") == true || $0.path.hasPrefix("/cdn-cgi/access/")
            }
            if (300..<400).contains(status), signIn == true {
                self = .signInAsked
            } else if [401, 403].contains(status), reason == nil {
                self = .refused
            } else {
                self = .answered(status: status, reason: reason)
            }
        }

        public var errorDescription: String? {
            switch self {
            case .signInAsked:
                "Cloudflare Access asked for a sign-in: add a Service Auth policy with this token to the server’s application."
            case .refused:
                "Cloudflare Access refused the service token."
            case .answered(let status, let reason):
                "The server answered \(status)" + (reason.map { ": \($0)." } ?? ".")
            case .unreadable:
                "The answer isn't one of a nirux-cloud server."
            }
        }
    }

    /// Never following a redirect: Access's sign-in page reads as a refusal,
    /// not as the page it leads to.
    public static func transport(over session: URLSession) -> Transport {
        { request in try await session.data(for: request, delegate: StayOnServer()) }
    }

    /// Keeps no cookie, cache or credential: each request gets in with its
    /// own token, never on the CF_Authorization cookie an earlier one got.
    public static var stateless: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return configuration
    }

    public static let network = transport(over: URLSession(configuration: stateless))
}

private final class StayOnServer: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        nil
    }
}
