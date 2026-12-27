import CryptoKit
import Foundation

/// Shared only by the two Keychains and the in-app scanner. An ordinary pairing secret is known to the server.
public struct LiveScreenGrant: Codable, Sendable {
    static let protocolName = "nirux.screen.v1"
    private static let prefix = protocolName + "."
    public let server: URL
    public let device: String
    public let installation: UUID
    public let channel: UUID
    let point: Data
    private let secret: Data
    private let created: Date

    public init?(server: URL, device: NiruxCloud.Device, installation: UUID, now: Date, makeID: () -> UUID = UUID.init) {
        guard device.state == .approved, let key = device.screenKey, let point = Data(base64URL: key) else { return nil }
        self.server = server
        self.device = device.id
        self.point = point
        self.installation = installation
        channel = makeID()
        secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        created = now
        guard valid else { return nil }
    }

    var valid: Bool {
        installation != channel && server.scheme == "https" && NiruxCloud.serverURL(server.absoluteString) == server
            && device.wholeMatch(of: /dev_[0-9A-Za-z]{10,40}/) != nil && secret.count == 32 && point.count == 65
            && (try? P256.Signing.PublicKey(x963Representation: point)) != nil
    }

    public func matches(_ row: NiruxCloud.Device) -> Bool {
        valid && row.id == device && row.state == .approved && row.screenKey == point.base64URL
    }

    public func matches(_ phone: NiruxCloud.PairedPhone, pairingID: String) -> Bool {
        valid && server == phone.server && device == phone.device && Data(SHA256.hash(data: point)).base64URL == pairingID
    }

    /// A cue to finish on the phone only after Allow succeeds. It conveys no authority.
    public var approvalCode: String { NiruxCloud.Pairing.code(publicKey: Data(channel.uuidString.utf8)) }

    public func code() throws -> String {
        Self.prefix + (try JSONEncoder().encode(self)).base64URL
    }

    public init?(scanning text: String, for phone: NiruxCloud.PairedPhone, pairingID: String, now: Date) {
        guard text.hasPrefix(Self.prefix), text.utf8.count <= 4096,
              let data = Data(base64URL: String(text.dropFirst(Self.prefix.count))),
              let grant = try? JSONDecoder().decode(Self.self, from: data),
              (-30...120).contains(now.timeIntervalSince(grant.created)), grant.matches(phone, pairingID: pairingID) else { return nil }
        self = grant
    }

    func key(for purpose: String, context: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: context,
                               info: Data("\(Self.protocolName) \(purpose)".utf8), outputByteCount: 32)
    }
}
