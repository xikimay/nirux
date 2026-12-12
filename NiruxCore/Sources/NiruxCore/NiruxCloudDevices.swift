import CryptoKit
import Foundation

extension NiruxCloud {
    /// Where a phone's pairing stands (nirux-cloud's specs/Pairing.tla): the
    /// Mac offers it, one phone claims it, the Mac allows or denies it; an
    /// offer or a claim left too long expires, and an allowed phone removed
    /// is revoked.
    public enum DeviceState: String, Codable, Sendable {
        case offered, claimed, approved, denied, expired, revoked
    }

    /// A phone paired with the server, or on its way, as the Mac reads it.
    public struct Device: Codable, Equatable, Sendable {
        public let id: String
        public let state: DeviceState
        /// The name the phone gave when it claimed.
        public let name: String?
        /// The six digits both screens show once a phone claimed.
        public let code: String?
        public let createdAt: String
        public let expiresAt: String
        public let approvedAt: String?
    }

    /// A pairing the Mac shows as a QR code, single use, until `expiresAt`.
    public struct DeviceOffer: Codable, Equatable, Sendable {
        public let id: String
        public let secret: String
        public let expiresAt: String
    }

    /// What a claim answers the phone that made it, each time it asks again.
    public struct DeviceClaimed: Codable, Equatable, Sendable {
        public let state: DeviceState
        public let code: String
    }

    public struct DeviceChallenge: Codable, Equatable, Sendable {
        public let challenge: String
        public let expiresAt: String
    }

    /// What a paired phone sends as `Authorization: Bearer`, until `expiresAt`.
    public struct DeviceToken: Codable, Equatable, Sendable {
        public let token: String
        public let expiresAt: String
    }

    /// Whether a server pairs phones.
    public enum Phones: Equatable, Sendable {
        case paired
        /// No phones' token set up on the server (deploy/README.md, Phones).
        case notSetUp
        /// A nirux-cloud from before phones.
        case tooOld

        /// What stands in the way of pairing a phone with `server`, if anything.
        public func obstacle(_ server: URL) -> String? {
            switch self {
            case .paired: nil
            case .notSetUp:
                "\(NiruxCloud.name(server)) offers no pairing yet: set up phones on the server as nirux-cloud’s deploy/README.md says (Phones)."
            case .tooOld: "\(NiruxCloud.name(server)) runs a nirux-cloud from before phones: update nirux-cloud on the server, then pair."
            }
        }
    }

    /// What the QR code carries to the phone: the server, the pairing and
    /// its secret, and the service token Access lets phones in with.
    public struct PairingCode: Equatable, Sendable {
        public let server: URL
        public let device: String
        public let secret: String
        public let token: ServiceToken

        public init(server: URL, device: String, secret: String, token: ServiceToken) {
            self.server = server
            self.device = device
            self.secret = secret
            self.token = token
        }

        /// nirux://pair?…: the iPhone's camera offers to open Nirux with it.
        public var url: URL {
            var parts = URLComponents()
            parts.scheme = "nirux"
            parts.host = "pair"
            parts.queryItems = [
                URLQueryItem(name: "server", value: server.absoluteString),
                URLQueryItem(name: "device", value: device),
                URLQueryItem(name: "secret", value: secret),
                URLQueryItem(name: "id", value: token.clientID),
                URLQueryItem(name: "key", value: token.clientSecret)
            ]
            return parts.url ?? server
        }

        public init?(url: URL) {
            guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.scheme == "nirux", parts.host == "pair"
            else { return nil }
            let value = { (name: String) in parts.queryItems?.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 } }
            guard let server = value("server").flatMap(NiruxCloud.serverURL), let device = value("device"),
                  let secret = value("secret"), Data(base64URL: secret)?.count == 32, let id = value("id"), let key = value("key")
            else { return nil }
            self.init(server: server, device: device, secret: secret, token: ServiceToken(clientID: id, clientSecret: key))
        }
    }

    /// The arithmetic of a pairing, as the server checks it
    /// (apps/api/src/edge/keys.ts): a P-256 public key travels as its 65-byte
    /// X9.63 point.
    public enum Pairing {
        /// HMAC-SHA256 of the public key under the QR code's secret.
        public static func proof(secret: String, publicKey: Data) -> String? {
            guard let key = Data(base64URL: secret) else { return nil }
            return Data(HMAC<SHA256>.authenticationCode(for: publicKey, using: SymmetricKey(data: key))).base64URL
        }

        /// The six digits the Mac and the phone both show for a claim.
        public static func code(publicKey: Data) -> String {
            let first = Data(SHA256.hash(data: publicKey)).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            let digits = String(first % 1_000_000)
            return String(repeating: "0", count: 6 - digits.count) + digits
        }

        /// What the phone signs for a token (packages/protocol's signedText).
        public static func signedText(device: String, challenge: String) -> Data {
            Data("nirux device token\n\(device)\n\(challenge)".utf8)
        }
    }
}

/// The key a phone pairs with: in its Secure Enclave on a device, in memory
/// on a simulator or in a test.
public protocol DeviceKey: Sendable {
    /// The 65-byte X9.63 point the server keeps.
    var point: Data { get }
    /// An ECDSA P-256 SHA-256 signature, DER-encoded as the server reads it.
    func sign(_ data: Data) throws -> Data
}

extension P256.Signing.PrivateKey: DeviceKey {
    public var point: Data { publicKey.x963Representation }
    public func sign(_ data: Data) throws -> Data { try signature(for: data).derRepresentation }
}

extension SecureEnclave.P256.Signing.PrivateKey: DeviceKey {
    public var point: Data { publicKey.x963Representation }
    public func sign(_ data: Data) throws -> Data { try signature(for: data).derRepresentation }
}

extension Data {
    /// Base64url, padded or not, as the server writes keys and secrets.
    public init?(base64URL: String) {
        let plain = base64URL.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: plain + String(repeating: "=", count: (4 - plain.count % 4) % 4))
    }

    public var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension NiruxCloudClient {
    /// Whether the server pairs phones. One with the pairing routes (protocol
    /// 5) says in `phones` whether they are set up; an older one says nothing.
    public func phones() async throws -> NiruxCloud.Phones {
        struct Spoken: Decodable { let phones: Bool? }
        do {
            let spoken: Spoken = try await send("GET", "protocol", timeout: 15)
            return switch spoken.phones {
            case true?: .paired
            case false?: .notSetUp
            case nil: .tooOld
            }
        } catch Failure.answered(status: 404, _) {
            return .tooOld
        }
    }

    /// The Mac's side: a new pairing, shown as a QR code.
    public func offerDevice() async throws -> NiruxCloud.DeviceOffer {
        try await send("POST", "devices")
    }

    public func device(_ id: String) async throws -> NiruxCloud.Device {
        try await send("GET", "devices/\(id)", timeout: 15)
    }

    /// Pairings offered or claimed, and phones paired.
    public func devices() async throws -> [NiruxCloud.Device] {
        try await send("GET", "devices", timeout: 15)
    }

    /// Allows the claim whose code the user compared with their phone's.
    public func approveDevice(_ id: String, code: String) async throws -> NiruxCloud.Device {
        try await send("POST", "devices/\(id)/approve", body: ["code": code])
    }

    public func denyDevice(_ id: String) async throws -> NiruxCloud.Device {
        try await send("POST", "devices/\(id)/deny")
    }

    /// Cancels an offer or a claim, or removes a paired phone at once.
    public func removeDevice(_ id: String) async throws -> NiruxCloud.Device {
        try await send("DELETE", "devices/\(id)", timeout: 10)
    }

    /// The phone's side: claims the pairing with its key; asked again, says
    /// where the pairing stands.
    public func claimDevice(_ id: String, publicKey: Data, proof: String, name: String) async throws -> NiruxCloud.DeviceClaimed {
        struct Claim: Encodable { let publicKey: String, proof: String, name: String }
        // Why: a pairing asks again each second; one claim stuck on its way mustn't hold it for a minute.
        return try await send("POST", "devices/\(id)/claim", body: Claim(publicKey: publicKey.base64URL, proof: proof, name: name), timeout: 10)
    }

    /// Tells the server where the phone rings: its APNs `token`, reached
    /// through Apple's sandbox for a build Xcode signed. A server that
    /// doesn't ring phones answers 409.
    public func ringHere(_ id: String, token: Data, sandbox: Bool) async throws {
        struct Push: Encodable { let token: String, sandbox: Bool }
        try await perform("PUT", "devices/\(id)/push", body: Push(token: token.map { String(format: "%02x", $0) }.joined(), sandbox: sandbox))
    }

    public func deviceChallenge(_ id: String) async throws -> NiruxCloud.DeviceChallenge {
        // Why: a phone signs in before its calls, Unpair's included: one stuck on its way mustn't hold it for a minute.
        try await send("POST", "devices/\(id)/challenge", timeout: 10)
    }

    /// Claims the pairing the QR code carries with the phone's key; asked
    /// again with the same key, says where the pairing stands.
    public func claim(_ pairing: NiruxCloud.PairingCode, key: any DeviceKey, name: String) async throws -> NiruxCloud.DeviceClaimed {
        guard let proof = NiruxCloud.Pairing.proof(secret: pairing.secret, publicKey: key.point) else {
            throw Failure.unreadable("the pairing's secret")
        }
        return try await claimDevice(pairing.device, publicKey: key.point, proof: proof, name: name)
    }

    /// A device token for an allowed phone: a fresh challenge, signed with the key that claimed.
    public func signIn(_ device: String, key: any DeviceKey) async throws -> NiruxCloud.DeviceToken {
        let asked = try await deviceChallenge(device)
        let signature = try key.sign(NiruxCloud.Pairing.signedText(device: device, challenge: asked.challenge))
        return try await deviceToken(device, challenge: asked.challenge, signature: signature)
    }

    /// A token for the challenge signed with the key that claimed (DER).
    public func deviceToken(_ id: String, challenge: String, signature: Data) async throws -> NiruxCloud.DeviceToken {
        try await send("POST", "devices/\(id)/token", body: ["challenge": challenge, "signature": signature.base64URL], timeout: 10)
    }
}

extension NiruxCloud {
    /// The task a ring is about: nirux-cloud's APNs payload carries it as
    /// `taskId`, beside `aps`.
    public static func ringingTask(_ payload: [AnyHashable: Any]) -> String? {
        payload["taskId"] as? String
    }
}
