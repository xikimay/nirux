import CryptoKit
import Foundation
import NiruxCore
import Testing

struct NiruxCloudDevicesTests {
    static let server = URL(string: "https://nirux.example.com")!
    static let phones = NiruxCloud.ServiceToken(clientID: "phones.access", clientSecret: "ph0nes")
    /// P-256's generator point: the vectors of nirux-cloud's keys.test.ts.
    static let generator = Data(base64URL: "BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU")!

    @Test func thePhoneProvesTheSecretAndShowsTheCodeAsTheServerChecksThem() {
        let secret = Data(repeating: 7, count: 32).base64URL
        #expect(NiruxCloud.Pairing.proof(secret: secret, publicKey: Self.generator) == "AeyP0WPkYcdLWMUs8dP2Xz2rRI4jQ3gQgxzbqpiRFbs")
        #expect(NiruxCloud.Pairing.code(publicKey: Self.generator) == "777187")
        #expect(NiruxCloud.Pairing.proof(secret: "not base64!", publicKey: Self.generator) == nil)
    }

    @Test func theQRCodeCarriesThePairingToThePhone() throws {
        let code = NiruxCloud.PairingCode(
            server: Self.server, device: "dev_0000000001", secret: Data(repeating: 1, count: 32).base64URL, token: Self.phones
        )
        #expect(code.url.scheme == "nirux" && code.url.host == "pair")
        #expect(NiruxCloud.PairingCode(url: code.url) == code)
        let tampered = { (name: String, value: String) -> URL in
            var parts = try #require(URLComponents(url: code.url, resolvingAgainstBaseURL: false))
            parts.queryItems = parts.queryItems?.map { $0.name == name ? URLQueryItem(name: name, value: value) : $0 }
            return try #require(parts.url)
        }
        #expect(NiruxCloud.PairingCode(url: try tampered("server", "http://nirux.example.com")) == nil, "never a token in the clear")
        #expect(NiruxCloud.PairingCode(url: try tampered("secret", "c2hvcnQ")) == nil)
        #expect(NiruxCloud.PairingCode(url: try tampered("key", "")) == nil)
        #expect(NiruxCloud.PairingCode(url: URL(string: "https://pair?device=x")!) == nil)
    }

    @Test func aPairedPhoneSignsInWithItsKeyAndCarriesItsToken() async throws {
        let sent = Seen()
        let key = P256.Signing.PrivateKey()
        let client = NiruxCloudClient(server: Self.server, token: Self.phones) { request in
            sent.keep(request)
            let answer: String = switch request.url!.path {
            case "/devices/dev_0000000001/claim": #"{"state":"approved","code":"123456"}"#
            case "/devices/dev_0000000001/challenge": #"{"challenge":"c","expiresAt":"2026-12-10T10:01:00.000Z"}"#
            case "/devices/dev_0000000001/token": #"{"token":"t0ken","expiresAt":"2026-12-10T11:00:00.000Z"}"#
            default: "[]"
            }
            return (Data(answer.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let publicKey = key.publicKey.x963Representation
        let claimed = try await client.claimDevice("dev_0000000001", publicKey: publicKey, proof: "p", name: "iPhone")
        let challenge = try await client.deviceChallenge("dev_0000000001")
        let text = NiruxCloud.Pairing.signedText(device: "dev_0000000001", challenge: challenge.challenge)
        let signature = try key.signature(for: text).derRepresentation
        let token = try await client.deviceToken("dev_0000000001", challenge: challenge.challenge, signature: signature)
        _ = try await NiruxCloudClient(server: Self.server, token: Self.phones, bearer: token.token, transport: { request in
            sent.keep(request)
            return (Data("[]".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }).tasks()

        #expect(claimed.state == .approved && claimed.code == "123456")
        #expect(String(data: text, encoding: .utf8) == "nirux device token\ndev_0000000001\nc")
        let requests = sent.requests
        #expect(requests.map { "\($0.httpMethod ?? "") \($0.url?.path ?? "")" } == [
            "POST /devices/dev_0000000001/claim", "POST /devices/dev_0000000001/challenge",
            "POST /devices/dev_0000000001/token", "GET /tasks"
        ])
        let claim = try JSONSerialization.jsonObject(with: try #require(requests[0].httpBody)) as? [String: String]
        #expect(claim?["publicKey"].flatMap { Data(base64URL: $0) } == publicKey)
        let signIn = try JSONSerialization.jsonObject(with: try #require(requests[2].httpBody)) as? [String: String]
        let sent2 = try #require(signIn?["signature"].flatMap { Data(base64URL: $0) })
        #expect(key.publicKey.isValidSignature(try P256.Signing.ECDSASignature(derRepresentation: sent2), for: text))
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(requests[3].value(forHTTPHeaderField: "Authorization") == "Bearer t0ken")
        #expect(requests[3].value(forHTTPHeaderField: "CF-Access-Client-Id") == "phones.access")
    }
}

extension NiruxCloudDevicesTests {
    /// A ring's payload, as nirux-cloud's apps/api/src/edge/apns.ts writes
    /// it, opens its task.
    @Test func aRingNamesItsTask() throws {
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(#"""
        {"aps":{"alert":{"body":"A task needs you"},"sound":"default","thread-id":"task_1","mutable-content":1},"taskId":"task_1","wait":"w1","opened":7}
        """#.utf8)) as? [AnyHashable: Any])
        #expect(NiruxCloud.ringingTask(payload) == "task_1")
        #expect(NiruxCloud.ringingWait(payload) == "w1")
        #expect(NiruxCloud.ringingOpened(payload) == 7)
        #expect(NiruxCloud.ringingTask(["aps": [:]]) == nil)
    }

    /// The server rings a phone at the APNs address it's given, as lowercase
    /// hex; one without an APNs key says so.
    @Test func aPhoneSaysWhereItRings() async throws {
        let sent = Seen()
        let answering = { (status: Int, body: String) in
            NiruxCloudClient(server: Self.server, token: Self.phones, bearer: "t0ken") { request in
                sent.keep(request)
                return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
        }
        try await answering(204, "").ringHere("dev_0000000001", token: Data([0x0A, 0xFF, 0x00]), sandbox: true)
        await #expect(throws: NiruxCloudClient.Failure.answered(status: 409, reason: "this server does not ring phones")) {
            try await answering(409, #"{"error":"this server does not ring phones"}"#).ringHere("dev_0000000001", token: Data([1]), sandbox: false)
        }
        let request = try #require(sent.requests.first)
        #expect("\(request.httpMethod ?? "") \(request.url?.path ?? "")" == "PUT /devices/dev_0000000001/push")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t0ken")
        let body = try JSONSerialization.jsonObject(with: try #require(request.httpBody)) as? [String: Any]
        #expect(body?["token"] as? String == "0aff00")
        #expect(body?["sandbox"] as? Bool == true)
    }

    /// What the iPhone app calls: claim with the QR code's secret, then sign in with the same key.
    @Test func aPhoneClaimsWithTheQRCodeAndSignsInWithItsKey() async throws {
        let sent = Seen()
        let key = P256.Signing.PrivateKey()
        let secret = Data(repeating: 7, count: 32).base64URL
        let pairing = NiruxCloud.PairingCode(server: Self.server, device: "dev_0000000002", secret: secret, token: Self.phones)
        let client = NiruxCloudClient(server: Self.server, token: Self.phones) { request in
            sent.keep(request)
            let answer: String = switch request.url!.path {
            case "/devices/dev_0000000002/claim": #"{"state":"claimed","code":"654321"}"#
            case "/devices/dev_0000000002/challenge": #"{"challenge":"c2","expiresAt":"2026-12-10T10:01:00.000Z"}"#
            default: #"{"token":"t2","expiresAt":"2026-12-10T11:00:00.000Z"}"#
            }
            return (Data(answer.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let claimed = try await client.claim(pairing, key: key, name: "iPhone")
        let token = try await client.signIn("dev_0000000002", key: key)

        #expect(claimed.code == "654321" && token.token == "t2")
        let claim = try JSONSerialization.jsonObject(with: try #require(sent.requests.first?.httpBody)) as? [String: String]
        #expect(claim?["proof"] == NiruxCloud.Pairing.proof(secret: secret, publicKey: key.point))
        #expect(claim?["publicKey"].flatMap { Data(base64URL: $0) } == key.point)
        let signIn = try JSONSerialization.jsonObject(with: try #require(sent.requests.last?.httpBody)) as? [String: String]
        let signature = try P256.Signing.ECDSASignature(derRepresentation: try #require(signIn?["signature"].flatMap { Data(base64URL: $0) }))
        #expect(key.publicKey.isValidSignature(signature, for: NiruxCloud.Pairing.signedText(device: "dev_0000000002", challenge: "c2")))
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [URLRequest] = []

    var requests: [URLRequest] { lock.withLock { kept } }
    func keep(_ request: URLRequest) { lock.withLock { kept.append(request) } }
}
