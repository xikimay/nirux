import CryptoKit
import Foundation
@testable import NiruxCore
import Testing

struct ScreenFixture {
    let signer = P256.Signing.PrivateKey()
    let server = URL(string: "https://api.example.test/nirux")!
    let token = NiruxCloud.ServiceToken(clientID: "test-id", clientSecret: "test-key")
    let scope = LiveScreenScope(task: "task_synthetic1", space: "test", target: UUID(), turn: UUID())!
    let device: NiruxCloud.Device
    let grant: LiveScreenGrant

    init(id: String = "dev_synthetic1") {
        device = NiruxCloud.Device(id: id, state: .approved, name: "test", code: nil, createdAt: "", expiresAt: "", approvedAt: "",
                                   screenKey: signer.point.base64URL)
        grant = LiveScreenGrant(server: server, device: device, installation: UUID(), now: Date())!
    }

    var phone: NiruxCloud.PairedPhone { .init(.init(server: server, device: device.id, secret: "", token: token)) }
    var pairing: String { NiruxCloud.Pairing.identifier(signer) }

    func client(phone: Bool, supported: Bool = true) -> NiruxCloudClient {
        NiruxCloudClient(server: server, token: token, bearer: phone ? "test-bearer" : nil, transport: { request in
            #expect(request.url?.lastPathComponent == "protocol")
            let version = #"{"version":7,"phones":true,"directMessagesV1":true,"directInterruptV1":true,"liveScreen":"nirux.screen.v1"}"#
            let data = Data((supported ? version : #"{"version":7,"liveMac":"nirux.journal.v2"}"#).utf8)
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
    }
}

struct LiveScreenSessionTests {
    private let fixture = ScreenFixture()

    @Test func aCodeNeedsTheOriginalServerDeviceAndKey() throws {
        let code = try fixture.grant.code()
        let other = ScreenFixture(id: "dev_synthetic2")
        let elsewhere = NiruxCloud.PairedPhone(.init(server: URL(string: "https://api.example.test/other")!,
                                                     device: fixture.device.id, secret: "", token: fixture.token))
        #expect(LiveScreenGrant(scanning: code, for: fixture.phone, pairingID: fixture.pairing, now: Date())?.channel == fixture.grant.channel)
        #expect(LiveScreenGrant(scanning: code, for: fixture.phone, pairingID: other.pairing, now: Date()) == nil)
        #expect(LiveScreenGrant(scanning: code, for: other.phone, pairingID: fixture.pairing, now: Date()) == nil)
        #expect(LiveScreenGrant(scanning: code, for: elsewhere, pairingID: fixture.pairing, now: Date()) == nil)
        #expect(LiveScreenGrant(scanning: code, for: fixture.phone, pairingID: fixture.pairing, now: .now + 180) == nil)
        var row = fixture.device
        row.screenKey = other.device.screenKey
        let changed = try #require(LiveScreenGrant(server: fixture.server, device: row, installation: UUID(), now: Date()))
        #expect(!fixture.grant.matches(row))
        #expect(!changed.matches(fixture.phone, pairingID: fixture.pairing))
        row.screenKey = nil
        #expect(LiveScreenGrant(server: fixture.server, device: row, installation: UUID(), now: Date()) == nil)
    }

    @Test func changingAnyBindingOrReplayingAPullFailsBeforeCapture() throws {
        let watch = ScreenWatch(fixture.grant, fixture.scope)
        let challenge = ScreenChallenge(watch)
        let session = try ScreenSession(fixture.grant, watch, challenge)
        let pull = try session.pull(1, signer: fixture.signer)
        try session.check(pull, expecting: 1)
        #expect(throws: (any Error).self) { try session.check(pull, expecting: 2) }
        #expect(throws: (any Error).self) { try session.check(session.pull(1, signer: P256.Signing.PrivateKey()), expecting: 1) }
        let reconnect = try ScreenSession(fixture.grant, watch, ScreenChallenge(watch))
        #expect(throws: (any Error).self) { try reconnect.check(pull, expecting: 1) }
        let fields = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(watch))
        for key in ["id", "taskId", "deviceId", "space", "channel", "turn", "target"] {
            var changed = fields
            changed[key] = ["taskId": "task_synthetic2", "deviceId": "dev_synthetic2"][key] ?? UUID().uuidString.lowercased()
            let replaced = try JSONDecoder().decode(ScreenWatch.self, from: JSONEncoder().encode(changed))
            #expect(throws: (any Error).self) {
                try ScreenSession(fixture.grant, replaced, challenge).check(pull, expecting: 1)
            }
        }
    }

    @Test func fullReplacementClearAndBounds() throws {
        let watch = ScreenWatch(fixture.grant, fixture.scope)
        let challenge = ScreenChallenge(watch)
        let session = try ScreenSession(fixture.grant, watch, challenge)
        let other = try ScreenSession(fixture.grant, watch, ScreenChallenge(watch))
        let text = String(repeating: "é", count: 8188)
        let preview = LiveScreenPreview(turn: fixture.scope.turn, after: 371, text: text)
        let frame = try session.frame(preview, seq: 1)
        #expect(try session.open(frame, expecting: 1) == preview)
        #expect(try session.open(session.frame(nil, seq: 2), expecting: 2) == nil)
        #expect(throws: (any Error).self) { try other.open(frame, expecting: 1) }
        #expect(throws: (any Error).self) { try session.open(frame, expecting: 2) }
        #expect(throws: (any Error).self) { try session.frame(.init(turn: fixture.scope.turn, after: 0, text: text + "!"), seq: 3) }
        let forged = ScreenFrame(type: frame.type, id: frame.id, seq: 2, box: frame.box)
        #expect(throws: (any Error).self) { try session.open(forged, expecting: 2) }
    }

    @Test func oldServersAndCrossedCredentialsDoNotUpgrade() async throws {
        for phone in [true, false] {
            let client = fixture.client(phone: phone)
            let request = try await client.screenRequest(for: fixture.grant, phone: phone)
            let path = phone ? "phone" : "mac"
            #expect(request.url?.absoluteString == "wss://api.example.test/nirux/screen/" + path)
            #expect(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == "nirux.screen.v1")
            #expect(request.value(forHTTPHeaderField: "Authorization") == (phone ? "Bearer test-bearer" : nil))
            #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == fixture.token.clientSecret)
            #expect(request.value(forHTTPHeaderField: "Origin") == nil)
            await #expect(throws: ScreenFailure.self) { try await client.screenRequest(for: fixture.grant, phone: !phone) }
            await #expect(throws: ScreenFailure.self) {
                try await fixture.client(phone: phone, supported: false).screenRequest(for: fixture.grant, phone: phone)
            }
        }
    }
}
