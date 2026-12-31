import Foundation
import NiruxCore
import Observation

@MainActor @Observable
final class Phone {
    struct Storage {
        var load: () throws -> PhonePairings
        var save: (PhonePairings) throws -> Void
        var make: () throws -> (signer: any DeviceKey, data: Data)
        var restore: (Data) throws -> any DeviceKey
        var liveGrant: (String) throws -> LiveScreenGrant? = { _ in nil }
        var saveGrant: (String, LiveScreenGrant?) throws -> Void = { _, _ in throw CocoaError(.fileWriteNoPermission) }
    }

    enum Stage: Equatable {
        case ready
        case unread(String)
        case scanning
        case verifyScreen(String)
        case claiming
        case waiting(code: String)
    }

    private(set) var stage = Stage.ready
    private(set) var pairings = PhonePairings()
    private(set) var lists: [String: TaskList] = [:]
    var active: TaskList? { pairings.selected.flatMap { lists[$0] } }
    /// Why: leaving the thread would lose the photo being taken in it, so a tapped notification waits.
    var opensRings: Bool { stage == .ready && active?.isTakingPhoto != true }
    var notice: String?
    let noteFiles: NoteFiles
    private let store: Storage
    private let deviceName: String
    private let transport: NiruxCloudClient.Transport
    private let checkOwner: @MainActor (String) async -> OwnerCheck
    private var pendingScreen: String?
    private var pairing: Task<Void, Never>?
    private var retryRemoval = false

    init(
        store: Storage, noteFiles: NoteFiles, deviceName: String,
        transport: @escaping NiruxCloudClient.Transport = NiruxCloudClient.network,
        checkOwner: @escaping @MainActor (String) async -> OwnerCheck = OwnerCheck.run
    ) {
        self.checkOwner = checkOwner
        self.noteFiles = noteFiles
        self.store = store
        self.deviceName = deviceName
        self.transport = transport
        read()
    }

    func reread() {
        noteFiles.retry()
        for list in lists.values where list.screenGrant == nil { restoreGrant(for: list) }
        if case .unread = stage { read() }
        if retryRemoval { _ = commit(pairings) }
    }

    private func read() {
        do {
            let loaded = try store.load()
            var restored: [String: TaskList] = [:]
            for item in loaded.saved {
                let key = try item.restore(using: store.restore)
                restored[item.id] = makeList(PhoneLink(item.phone, key: key, transport: transport), hidden: item.hidden ?? [:])
            }
            apply(loaded, lists: restored)
            stage = .ready
        } catch {
            stage = .unread(String(localized: "Nirux couldn’t read this iPhone’s pairings. \(error.localizedDescription)"))
        }
    }

    private func makeList(_ link: PhoneLink, hidden: [String: PhonePairings.HiddenReply] = [:]) -> TaskList {
        let list = TaskList(link: link, checkOwner: checkOwner, hidden: hidden, saveHidden: { [weak self] changes in
            guard let self, active?.link === link else { return false }
            var updated = pairings
            updated.setHidden(changes, for: link.pairingID)
            return commit(updated)
        }) { [weak self] note in
            self?.revoked(link, note: note)
        }
        list.screenFeed = .live()
        restoreGrant(for: list)
        return list
    }

    private func restoreGrant(for list: TaskList) {
        let link = list.link
        if let grant = try? store.liveGrant(link.pairingID), grant.matches(link.phone, pairingID: link.pairingID) {
            list.screenGrant = grant
        }
    }

    private func forgetGrant(for list: TaskList) {
        list.screenGrant = nil
        try? store.saveGrant(list.link.pairingID, nil)
    }

    func removeLiveScreen() {
        guard let list = active else { return }
        do {
            try store.saveGrant(list.link.pairingID, nil)
            list.screenGrant = nil
        } catch { notice = String(localized: "Couldn’t remove the live text link.") }
    }

    func confirmLiveScreen(_ digits: String) {
        guard case .verifyScreen = stage, let code = pendingScreen else { return }
        guard let list = active,
              let grant = LiveScreenGrant(scanning: code, for: list.link.phone, pairingID: list.link.pairingID, now: Date()) else {
            cancel()
            notice = String(localized: "This live text code expired or belongs to another pairing.")
            return
        }
        guard digits == grant.approvalCode else {
            notice = String(localized: "Enter the six digits shown on your Mac after you choose Allow.")
            return
        }
        cancel()
        do {
            try store.saveGrant(list.link.pairingID, grant)
            list.screenGrant = grant
        } catch { notice = String(localized: "Couldn’t save the live text link.") }
    }

    private func apply(_ updated: PhonePairings, lists next: [String: TaskList]) {
        for (id, list) in lists where next[id] !== list || (id == pairings.selected && id != updated.selected) {
            list.setSelected(false)
        }
        lists = next
        pairings = updated
        for (id, list) in lists {
            list.setSelected(id == pairings.selected)
        }
    }

    private func commit(_ updated: PhonePairings, lists next: [String: TaskList]? = nil) -> Bool {
        do {
            try store.save(updated)
            if next != nil || updated.selected != pairings.selected {
                apply(updated, lists: next ?? lists)
            } else {
                pairings = updated
            }
            retryRemoval = false
            return true
        } catch {
            notice = String(localized: "Couldn’t save this change. \(error.localizedDescription)")
            return false
        }
    }

    @discardableResult
    func select(_ id: String) -> Bool {
        if pairings.selected == id { return true }
        var updated = pairings
        updated.select(id)
        return updated.selected == id && commit(updated)
    }

    func list(for ring: PhoneRing) -> TaskList? {
        guard let origin = pairings.destination(for: ring) else { return nil }
        return lists[origin.id]
    }

    func open(_ ring: PhoneRing) -> Bool {
        list(for: ring) != nil && select(ring.pairing)
    }

    @discardableResult
    func rename(_ id: String, to name: String) -> Bool {
        var updated = pairings
        updated.rename(id, to: name)
        return commit(updated)
    }

    func scan() {
        guard stage == .ready else { return }
        stage = .scanning
    }

    @discardableResult
    func scanned(_ text: String) -> Bool {
        guard stage == .scanning else { return false }
        if text.hasPrefix("nirux.screen.") {
            guard let link = active?.link,
                  let grant = LiveScreenGrant(scanning: text, for: link.phone, pairingID: link.pairingID, now: Date()) else {
                stage = .ready
                notice = String(localized: "This live text code expired or belongs to another pairing.")
                return true
            }
            pendingScreen = text
            stage = .verifyScreen(NiruxCloud.name(grant.server))
            return true
        }
        guard let url = URL(string: text), let code = NiruxCloud.PairingCode(url: url) else { return false }
        if let existing = pairings.existing(code.server) {
            stage = .ready
            notice = String(localized: "\(existing.address) is already paired. Computers on this server share one list.")
            return true
        }
        pair(code)
        return true
    }

    func cancel() {
        switch stage {
        case .scanning, .verifyScreen: pendingScreen = nil
        case .claiming, .waiting: notice = String(localized: "Stopped here. \(Self.deny)")
        case .ready, .unread: return
        }
        pairing?.cancel()
        stage = .ready
    }

    private static let deny = String(localized: "If approval is pending, choose Deny on your computer. If Nirux Cloud lists the new pairing, remove it.")

    func unpair(_ item: PhonePairings.Saved) async {
        guard let list = lists[item.id] else { return }
        var updated = pairings
        updated.remove(item.id)
        guard commit(updated, lists: lists.filter { $0.key != item.id }) else { return }
        forgetGrant(for: list)
        list.forget()
        noteFiles.retire(noteFiles.file(for: item.phone))
        do {
            _ = try await list.link.call { try await $0.removeDevice(item.phone.device) }
        } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
        } catch {
            notice = String(localized: """
                Unpaired here. \(item.address) didn’t confirm removal. In Nirux Cloud, remove this iPhone \
                under Devices on Mac or revoke it under Paired iPhones on Windows.
                """)
        }
    }

    private func revoked(_ link: PhoneLink, note: String?) {
        let id = link.pairingID
        guard let list = lists[id], list.link === link else { return }
        forgetGrant(for: list)
        var updated = pairings
        updated.remove(id)
        let remaining = lists.filter { $0.key != id }
        if commit(updated, lists: remaining) {
            notice = note.map { "\(NiruxCloud.name(link.phone.server)) · \($0)" }
        } else {
            apply(updated, lists: remaining)
            retryRemoval = true
        }
        // Token registration can discover revocation before this list ever opened its notes.
        noteFiles.retire(noteFiles.file(for: link.phone))
    }

    private func pair(_ code: NiruxCloud.PairingCode) {
        stage = .claiming
        pairing = Task {
            guard !Task.isCancelled else { return }
            defer { if !Task.isCancelled { stage = .ready } }
            let key: (signer: any DeviceKey, data: Data)
            do {
                key = try store.make()
            } catch {
                return notice = NiruxCloud.phoneDiagnosis(of: error, server: code.server)
            }
            let phone = NiruxCloud.PairedPhone(code)
            let link = PhoneLink(phone, key: key.signer, transport: transport)
            // A cancelled claim can still be approved. Only its new key can remove it.
            let abandon: () -> Void = { Task { _ = try? await link.call { try await $0.removeDevice(phone.device) } } }
            do {
                let client = NiruxCloudClient(server: code.server, token: code.token, transport: transport)
                let end = try await client.pair(code, key: key.signer, name: deviceName) { @MainActor shown in
                    guard !Task.isCancelled else { return }
                    self.stage = .waiting(code: shown)
                }
                guard !Task.isCancelled else { return abandon() }
                switch end {
                case .allowed:
                    let item = PhonePairings.Saved(phone: phone, keyData: key.data, key: key.signer)
                    var updated = pairings
                    try updated.add(item)
                    var added = lists
                    added[item.id] = makeList(link)
                    guard commit(updated, lists: added) else {
                        abandon()
                        notice = [notice, Self.deny].compactMap { $0 }.joined(separator: " ")
                        return
                    }
                case .denied: notice = String(localized: "Pairing denied on your computer.")
                case .expired: notice = String(localized: "Code expired or cancelled. Scan a new code.")
                }
            } catch {
                abandon()
                guard !Task.isCancelled else { return }
                notice = "\(NiruxCloud.pairingDiagnosis(of: error, server: code.server)) \(Self.deny)"
            }
        }
    }
}
