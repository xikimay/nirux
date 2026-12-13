import Foundation
import NiruxCore
import Testing

struct NiruxCloudLiveTests {
    private static let token = NiruxCloud.ServiceToken(clientID: "mac.access", clientSecret: "example")

    private func client(_ url: String, bearer: String? = nil, capability: String? = nil) -> NiruxCloudClient {
        NiruxCloudClient(server: URL(string: url)!, token: Self.token, bearer: bearer, transport: { request in
            #expect(request.url?.lastPathComponent == "protocol")
            let data = try JSONSerialization.data(withJSONObject: capability.map { ["liveMac": $0] } ?? [:])
            return (data, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
    }

    @MainActor @Test func eachTaskResumesAtItsOwnCursorAndOnlyNewSignalsRefreshTheMac() async throws {
        let api = client("https://cloud.example:9443/path", capability: "nirux.journal.v2")
        var changes = 0
        try await api.watchMac(after: ["b": 3, "a": 1], over: { request, watches, receive in
            #expect(request.url?.absoluteString == "wss://cloud.example:9443/path/live/mac")
            #expect(request.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") == "nirux.journal.v2")
            #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Id") == Self.token.clientID)
            #expect(request.value(forHTTPHeaderField: "CF-Access-Client-Secret") == Self.token.clientSecret)
            #expect(request.value(forHTTPHeaderField: "Origin") == nil)
            struct Watch: Decodable { let taskId, type: String; let after: Int }
            let frames = try watches.map { try JSONDecoder().decode(Watch.self, from: Data($0.utf8)) }
            #expect(frames.map(\.taskId) == ["a", "b"])
            #expect(frames.map(\.after) == [1, 3])
            #expect(frames.allSatisfy { $0.type == "watch" })
            try await receive(#"{"type":"entry","entry":{"taskId":"a","seq":2,"type":"steps"}}"#)
            try await receive(#"{"type":"entry","entry":{"taskId":"b","seq":4,"type":"permission.requested"}}"#)
            try await receive(#"{"type":"entry","entry":{"taskId":"b","seq":4,"type":"permission.requested"}}"#)
            try await receive(#"{"type":"entry","entry":{"taskId":"a","seq":3,"type":"wait.opened"}}"#)
        }, changed: { changes += 1 })
        #expect(changes == 2)
    }

    @Test func aGapOrAnotherTaskEndsTheStreamBeforeAnAlert() async {
        let api = client("https://cloud.example", capability: "nirux.journal.v2")
        for frame in [
            #"{"type":"entry","entry":{"taskId":"a","seq":3,"type":"wait.opened"}}"#,
            #"{"type":"entry","entry":{"taskId":"b","seq":2,"type":"wait.opened"}}"#
        ] {
            await #expect(throws: NiruxCloudClient.Failure.self) {
                try await api.watchMac(after: ["a": 1], over: { _, _, receive in try await receive(frame) },
                                       changed: { Issue.record("unexpected alert") })
            }
        }
    }

    @Test func anOlderServerAndAPhoneCannotOpenTheNativeRoute() async throws {
        let url = "https://cloud.example"
        for api in [client(url), client(url, capability: "unknown"), client(url, bearer: "phone", capability: "nirux.journal.v2"),
                    client("http://localhost", capability: "nirux.journal.v2")] {
            try await api.watchMac(after: ["a": 0], over: { _, _, _ in Issue.record("unexpected connection") }, changed: {})
        }
    }
}
