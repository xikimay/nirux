import CryptoKit
import Foundation

public struct LiveScreenScope: Hashable, Sendable {
    public let task: String
    public let space: String
    public let target: UUID
    public let turn: UUID

    public init?(_ row: NiruxCloud.TaskSummary) {
        guard !row.requiresLeadAccess, row.owner == .mac, row.wanted == .mac, row.status == "working",
              let space = row.space, let direct = row.directMessagesV1, direct.mode == .send,
              let offer = row.directInterruptV1, offer.seenAt == direct.seenAt else { return nil }
        self.init(task: row.id, space: space.id, target: direct.target, turn: offer.turn)
    }

    init?(task: String, space: String, target: UUID, turn: UUID) {
        guard task.wholeMatch(of: /task_[0-9A-Za-z]{10,40}/) != nil, !space.isEmpty, space.utf8.count <= 512 else { return nil }
        self.task = task
        self.space = space
        self.target = target
        self.turn = turn
    }
}

enum ScreenFailure: Error {
    case invalid, expired, unsupported
}

extension UUID {
    fileprivate var wire: String { uuidString.lowercased() }
}

struct ScreenWatch: Codable, Sendable {
    let type: String
    let deviceId, channel, id, taskId, space, target, turn: String

    init(_ grant: LiveScreenGrant, _ scope: LiveScreenScope, makeID: () -> UUID = UUID.init) {
        type = "watch"
        deviceId = grant.device
        channel = grant.channel.wire
        id = makeID().wire
        taskId = scope.task
        space = scope.space
        target = scope.target.wire
        turn = scope.turn.wire
    }

    func scope(for grant: LiveScreenGrant) throws -> LiveScreenScope {
        guard type == "watch", deviceId == grant.device, channel == grant.channel.wire, UUID(uuidString: id)?.wire == id,
              let targetID = UUID(uuidString: target), targetID.wire == target,
              let turnID = UUID(uuidString: turn), turnID.wire == turn,
              let scope = LiveScreenScope(task: taskId, space: space, target: targetID, turn: turnID) else { throw ScreenFailure.invalid }
        return scope
    }
}

struct ScreenChallenge: Codable {
    let type: String
    let id, nonce: String

    init(_ watch: ScreenWatch, makeID: () -> UUID = UUID.init) {
        type = "challenge"
        id = watch.id
        nonce = makeID().wire
    }
}

struct ScreenPull: Codable {
    let type: String
    let id: String
    let seq: Int
    let proof: String
    let signature: String?
}

struct ScreenFrame: Codable {
    let type: String
    let id: String
    let seq: Int
    let box: String
}

struct ScreenSession {
    let scope: LiveScreenScope
    let id: String
    private let signingKey: P256.Signing.PublicKey
    private let pulls, frames: SymmetricKey
    private let context: Data

    init(_ grant: LiveScreenGrant, _ watch: ScreenWatch, _ challenge: ScreenChallenge) throws {
        guard challenge.type == "challenge", challenge.id == watch.id,
              UUID(uuidString: challenge.nonce)?.wire == challenge.nonce else { throw ScreenFailure.invalid }
        id = watch.id
        scope = try watch.scope(for: grant)
        signingKey = try P256.Signing.PublicKey(x963Representation: grant.point)
        let fields = [LiveScreenGrant.protocolName, grant.server.absoluteString, grant.point.base64URL, grant.installation.wire, watch.channel,
                      watch.deviceId, watch.taskId, watch.space, watch.target, watch.turn, id, challenge.nonce]
        context = try JSONEncoder().encode(fields)
        pulls = grant.key(for: "pull", context: context)
        frames = grant.key(for: "frame", context: context)
    }

    private func signed(_ seq: Int) -> Data {
        Data("nirux screen pull \(seq)\n".utf8) + context
    }

    func pull(_ seq: Int, signer: any DeviceKey) throws -> ScreenPull {
        let data = signed(seq)
        let proof = HMAC<SHA256>.authenticationCode(for: data, using: pulls)
        return try ScreenPull(type: "pull", id: id, seq: seq, proof: Data(proof).base64URL,
                              signature: seq == 1 ? signer.sign(data).base64URL : nil)
    }

    func check(_ pull: ScreenPull, expecting seq: Int) throws {
        guard pull.type == "pull", pull.id == id, pull.seq == seq, let proof = Data(base64URL: pull.proof),
              HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: signed(seq), using: pulls) else { throw ScreenFailure.invalid }
        if seq == 1 {
            guard let raw = pull.signature.flatMap(Data.init(base64URL:)),
                  signingKey.isValidSignature(try .init(derRepresentation: raw), for: signed(seq)) else { throw ScreenFailure.invalid }
        } else if pull.signature != nil { throw ScreenFailure.invalid }
    }

    func frame(_ preview: LiveScreenPreview?, seq: Int) throws -> ScreenFrame {
        var data = Data()
        if let preview {
            guard preview.turn == scope.turn, preview.after >= 0, (1...16376).contains(preview.text.utf8.count) else { throw ScreenFailure.invalid }
            data = withUnsafeBytes(of: UInt64(preview.after).bigEndian) { Data($0) }
            data.append(contentsOf: preview.text.utf8)
        }
        let sealed = try AES.GCM.seal(data, using: frames, authenticating: signed(seq))
        guard let box = sealed.combined else { throw ScreenFailure.invalid }
        return ScreenFrame(type: "frame", id: id, seq: seq, box: box.base64URL)
    }

    func open(_ frame: ScreenFrame, expecting seq: Int) throws -> LiveScreenPreview? {
        guard frame.type == "frame", frame.id == id, frame.seq == seq, let box = Data(base64URL: frame.box),
              (28...16412).contains(box.count) else { throw ScreenFailure.invalid }
        let data = try AES.GCM.open(.init(combined: box), using: frames, authenticating: signed(seq))
        if data.isEmpty { return nil }
        guard data.count > 8, let after = Int(exactly: data.prefix(8).reduce(UInt64(0)) { $0 << 8 | UInt64($1) }),
              let text = String(data: data.dropFirst(8), encoding: .utf8) else { throw ScreenFailure.invalid }
        return LiveScreenPreview(turn: scope.turn, after: after, text: text)
    }
}
