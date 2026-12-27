import Foundation

extension NiruxCloud {
    /// How a phone's pairing ended.
    public enum PhonePairing: Equatable, Sendable {
        /// The Mac allowed it: the phone signs in with `PhoneLink`.
        case allowed
        case denied
        /// The code ran out, or the Mac cancelled the pairing.
        case expired
    }

    /// What a paired phone keeps to reach the server, beside its key.
    public struct PairedPhone: Codable, Equatable, Sendable {
        public let server: URL
        public let device: String
        public let token: ServiceToken

        public init(_ pairing: PairingCode) {
            server = pairing.server
            device = pairing.device
            token = pairing.token
        }
    }
}

extension NiruxCloud {
    /// What `error` means on a phone, which holds the token its pairing gave
    /// and nothing to set: the Mac's advice on tokens becomes pairing again.
    public static func phoneDiagnosis(of error: Error, server: URL) -> String {
        switch error {
        case let cut as URLError where cut.code == .notConnectedToInternet:
            String(localized: "This iPhone is offline.")
        case _ where refusesTheToken(error):
            String(localized: """
                \(name(server)) no longer takes the token this iPhone was paired with: check the phones’ token in your Mac’s \
                Settings › Nirux Cloud › Devices, then pair this iPhone again.
                """)
        default:
            diagnosis(of: error, server: server)
        }
    }

    /// `phoneDiagnosis` while the phone pairs: a token refused is the one the code carried.
    public static func pairingDiagnosis(of error: Error, server: URL) -> String {
        guard refusesTheToken(error) else { return phoneDiagnosis(of: error, server: server) }
        return String(localized: """
            \(name(server)) refused the phones’ token this code carried: check it in your Mac’s Settings › Nirux Cloud › \
            Devices, then show a new code.
            """)
    }

    private static func refusesTheToken(_ error: Error) -> Bool {
        switch error {
        case NiruxCloudClient.Failure.signInAsked, NiruxCloudClient.Failure.refused,
             NiruxCloudClient.Failure.answered(403, "Cloudflare Access refused this request"):
            true
        default:
            false
        }
    }
}

extension NiruxCloudClient.Failure {
    /// The server or the way to it failed, or asked to wait, not the request:
    /// asking again may work.
    public var isPassing: Bool {
        if case .answered(let status, _) = self { status >= 500 || [408, 429].contains(status) } else { false }
    }

    /// The server itself says it no longer knows this phone: removed on the
    /// Mac or already here, or never allowed. Anything else leaves the pairing be.
    public var saysThePhoneIsGone: Bool {
        [
            Self.answered(status: 409, reason: "this device is not allowed"), .answered(status: 404, reason: "device not found"),
            .answered(status: 409, reason: "this device is already removed, denied or expired")
        ].contains(self)
    }

    /// The pairing ran out before this phone claimed it, or the server no longer has it.
    var saysTheCodeRanOut: Bool {
        [Self.answered(status: 409, reason: "this code has expired"), .answered(status: 404, reason: "device not found")].contains(self)
    }

    /// The token was asked for after the challenge expired: a slow network.
    var saysTheChallengeExpired: Bool { self == .answered(status: 409, reason: "this challenge is used or expired") }
}

extension NiruxCloudClient {
    /// Claims the pairing and hands `claimed` the code the Mac shows beside
    /// Allow, worked out here from the phone's own key, then asks again every
    /// `interval` until the Mac answers. A failure that may pass is asked
    /// again, up to `tries` failures in a row: asked again with the same key,
    /// a claim is the same. Counted in tries, not time, so a phone locked for
    /// a while still asks again on coming back.
    public func pair(
        _ pairing: NiruxCloud.PairingCode, key: any DeviceKey, name: String, every interval: Duration = .seconds(1),
        tries: Int = 150, claimed: @Sendable (_ code: String) async -> Void
    ) async throws -> NiruxCloud.PhonePairing {
        let code = NiruxCloud.Pairing.code(publicKey: key.point)
        var failed = 0
        var shown = false
        while true {
            let answer: NiruxCloud.DeviceClaimed
            do {
                answer = try await claim(pairing, key: key, name: name)
                failed = 0
            } catch let failure as Failure where failure.saysTheCodeRanOut {
                return .expired
            } catch {
                failed += 1
                guard Self.mayPass(error, once: shown), failed < tries else { throw error }
                try await Task.sleep(for: interval)
                continue
            }
            guard answer.code == code else { throw Failure.unreadable("the server’s code is not this iPhone’s") }
            switch answer.state {
            case .claimed: break
            case .approved: return .allowed
            case .denied: return .denied
            case .offered, .expired, .revoked: return .expired
            }
            if !shown {
                shown = true
                await claimed(code)
            }
            try await Task.sleep(for: interval)
        }
    }

    /// The server failed, or the way to it was cut: not the phone's doing.
    /// Once the Mac shows the code, any cut on the way may pass (the phone
    /// moving from Wi-Fi to cellular): the claim it made still waits there.
    static func mayPass(_ error: any Error, once claimed: Bool) -> Bool {
        if let failure = error as? Failure { return failure.isPassing }
        guard let cut = error as? URLError, cut.code != .cancelled else { return false }
        return claimed || [.networkConnectionLost, .timedOut, .cannotConnectToHost].contains(cut.code)
    }
}

/// A paired phone's way to the server: its device token, asked for again
/// when it runs out or the server turns it down.
public actor PhoneLink {
    public nonisolated let phone: NiruxCloud.PairedPhone
    public nonisolated let pairingID: String
    private let key: any DeviceKey
    private let transport: NiruxCloudClient.Transport
    private let now: @Sendable () -> Date
    private var held: NiruxCloud.DeviceToken?
    /// Calls waiting on the sign-in under way, nil when none is: calls made
    /// at once share one.
    private(set) var waiting: [CheckedContinuation<NiruxCloud.DeviceToken?, any Error>]?

    public init(
        _ phone: NiruxCloud.PairedPhone, key: any DeviceKey, token: NiruxCloud.DeviceToken? = nil,
        transport: @escaping NiruxCloudClient.Transport = NiruxCloudClient.network, now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.phone = phone
        self.pairingID = NiruxCloud.Pairing.identifier(key)
        self.key = key
        self.held = token
        self.transport = transport
        self.now = now
    }

    public nonisolated func leadOfferTimeLeft(_ target: NiruxCloud.DirectTarget) -> TimeInterval {
        guard target.mode == .send, let stamp = target.seenAt,
              let seen = try? Date(stamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else { return 0 }
        let age = now().timeIntervalSince(seen)
        return age < 0 ? 0 : max(0, 120 - age)
    }

    /// Recheck the caller before signing in and before each attempt, including the retry after a 401.
    public func call<Answer: Sendable>(
        checking check: (@Sendable () async throws -> Void)? = nil,
        _ body: @Sendable (NiruxCloudClient) async throws -> Answer
    ) async throws -> Answer {
        let used = if let fresh { fresh } else { try await signIn(checking: check) }
        try await check?()
        do {
            return try await body(client(used))
        } catch NiruxCloudClient.Failure.answered(401, _) {
            let renewed = if let held, held != used { held } else { try await signIn(checking: check) }
            try await check?()
            return try await body(client(renewed))
        }
    }

    public func watchScreen(
        _ scope: LiveScreenScope, grant: LiveScreenGrant,
        receive: @escaping @MainActor @Sendable (LiveScreenPreview?) throws -> Void
    ) async throws {
        guard grant.matches(phone, pairingID: pairingID) else { throw CancellationError() }
        try await call { [key] client in
            try await client.watchScreen(scope, grant: grant, signer: key, receive: receive)
        }
    }

    private var fresh: NiruxCloud.DeviceToken? {
        let ends = held.flatMap { try? Date($0.expiresAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }
        guard let ends, ends.addingTimeInterval(-60) > now() else { return nil }
        return held
    }

    private func signIn(checking check: (@Sendable () async throws -> Void)?) async throws -> NiruxCloud.DeviceToken {
        if waiting != nil {
            if let token = try await withCheckedThrowingContinuation({ waiting?.append($0) }) { return token }
            return try await signIn(checking: check)
        }
        waiting = []
        let token: Result<NiruxCloud.DeviceToken, any Error>
        do { token = .success(try await askToken(checking: check)) } catch { token = .failure(error) }
        if case .success(let fresh) = token { held = fresh }
        // Why: a sign-in cancelled with its caller fails no other call: each waiting one signs in again (nil).
        let shared: Result<NiruxCloud.DeviceToken?, any Error>
        if case .failure(let error) = token, Task.isCancelled || error is CancellationError {
            shared = .success(nil)
        } else {
            shared = token.map { $0 }
        }
        for waiter in waiting ?? [] { waiter.resume(with: shared) }
        waiting = nil
        return try token.get()
    }

    private func askToken(checking check: (@Sendable () async throws -> Void)?) async throws -> NiruxCloud.DeviceToken {
        do {
            return try await client(nil).signIn(phone.device, key: key, checking: check)
        } catch let failure as NiruxCloudClient.Failure where failure.saysTheChallengeExpired {
            return try await client(nil).signIn(phone.device, key: key, checking: check)
        }
    }

    private func client(_ token: NiruxCloud.DeviceToken?) -> NiruxCloudClient {
        NiruxCloudClient(server: phone.server, token: phone.token, bearer: token?.token, transport: transport)
    }
}
