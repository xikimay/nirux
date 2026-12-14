import NiruxCore
import Observation
import UIKit

/// The phone's place with the server: unpaired, pairing, or paired.
@MainActor @Observable
final class Phone {
    enum Stage {
        case unpaired(note: String?)
        /// The Keychain couldn't give the pairing, locked maybe: read again on coming back.
        case unread(note: String)
        case scanning
        case claiming
        /// Claimed: the Mac shows this code beside Allow.
        case waiting(code: String)
        case paired(PhoneLink)
        /// Telling the server, before forgetting the pairing here.
        case unpairing
    }

    private(set) var stage: Stage
    let noteFiles: NoteFiles
    private let store: PhoneStore
    private var pairing: Task<Void, Never>?

    init(store: PhoneStore, noteFiles: NoteFiles) {
        self.noteFiles = noteFiles
        self.store = store
        stage = Self.read(store)
        #if DEBUG && targetEnvironment(simulator)
        // Why: the simulator has no camera; `-pairingLink nirux://pair?…` at launch scans that link.
        if case .unpaired = stage, let link = UserDefaults.standard.string(forKey: "pairingLink") {
            stage = .scanning
            scanned(link)
        }
        #endif
    }

    func reread() {
        noteFiles.retry()
        guard case .unread = stage else { return }
        stage = Self.read(store)
    }

    private static func read(_ store: PhoneStore) -> Stage {
        do {
            return try store.load().map { .paired(PhoneLink($0.phone, key: $0.key)) } ?? .unpaired(note: nil)
        } catch {
            return .unread(
                note: "Nirux couldn’t read this iPhone’s pairing: \(error.localizedDescription) Reopen Nirux; "
                    + "before pairing again, remove this iPhone on your Mac, in Settings › Nirux Cloud › Devices."
            )
        }
    }

    func scan() {
        switch stage {
        case .unpaired, .unread: stage = .scanning
        case .scanning, .claiming, .waiting, .paired, .unpairing: return
        }
    }

    /// What the scanner read; only a Nirux pairing code is taken.
    @discardableResult
    func scanned(_ text: String) -> Bool {
        guard case .scanning = stage, let url = URL(string: text), let code = NiruxCloud.PairingCode(url: url) else { return false }
        pair(code)
        return true
    }

    /// Stops pairing here. A claim the Mac shows can only be ended there:
    /// the phone has no way to withdraw it, and one on its way may arrive.
    func cancel() {
        let claimed: Bool
        switch stage {
        case .scanning: claimed = false
        case .claiming, .waiting: claimed = true
        case .unpaired, .unread, .paired, .unpairing: return
        }
        pairing?.cancel()
        stage = .unpaired(note: claimed ? "Stopped here. \(Self.deny)" : nil)
    }

    private static let deny = "If your Mac asks to allow this iPhone, choose Deny; if it lists it under Devices, remove it there."

    /// Tells the server, then forgets here; when the server can't be told,
    /// says to remove the phone on the Mac.
    func unpair(notes: LocalNotes) async {
        guard case .paired(let link) = stage else { return }
        notes.erase()
        stage = .unpairing
        var note: String?
        do {
            _ = try await link.call { [device = link.phone.device] in try await $0.removeDevice(device) }
        } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
        } catch {
            note = "Unpaired here, but \(NiruxCloud.name(link.phone.server)) couldn’t be told: "
                + "remove this iPhone on your Mac, in Settings › Nirux Cloud › Devices."
        }
        store.delete()
        stage = .unpaired(note: note)
    }

    /// The server no longer knows the phone `link` pairs, or it was
    /// unpaired; a link already gone leaves the phone as it is.
    func forget(_ link: PhoneLink, note: String?) {
        guard case .paired(let current) = stage, current === link else { return }
        store.delete()
        stage = .unpaired(note: note)
    }

    private func pair(_ code: NiruxCloud.PairingCode) {
        stage = .claiming
        pairing = Task { [store] in
            let key: (signer: any DeviceKey, data: Data)
            do {
                key = try PhoneKey.make()
            } catch {
                return stage = .unpaired(note: NiruxCloud.phoneDiagnosis(of: error, server: code.server))
            }
            let phone = NiruxCloud.PairedPhone(code)
            let link = PhoneLink(phone, key: key.signer)
            // Why: a key not kept is lost with this screen; the Mac would list a phone nobody holds. Its own
            // task, so a cancelled pairing still reaches the server; only a phone allowed can sign in to remove itself.
            let abandon: () -> Void = { Task { _ = try? await link.call { try await $0.removeDevice(phone.device) } } }
            do {
                let client = NiruxCloudClient(server: code.server, token: code.token)
                let end = try await client.pair(code, key: key.signer, name: UIDevice.current.name) { @MainActor shown in
                    guard !Task.isCancelled else { return }
                    self.stage = .waiting(code: shown)
                }
                guard !Task.isCancelled else { return abandon() }
                switch end {
                case .allowed:
                    do {
                        try store.save(PhoneStore.Saved(phone: phone, keyData: key.data))
                        stage = .paired(link)
                    } catch {
                        abandon()
                        stage = .unpaired(note: "\(NiruxCloud.phoneDiagnosis(of: error, server: code.server)) \(Self.deny)")
                    }
                case .denied: stage = .unpaired(note: "Your Mac denied this pairing.")
                case .expired: stage = .unpaired(note: "The code ran out, or your Mac cancelled it. Show a new code on your Mac, then scan it.")
                }
            } catch {
                abandon()
                guard !Task.isCancelled else { return }
                stage = .unpaired(note: "\(NiruxCloud.pairingDiagnosis(of: error, server: code.server)) \(Self.deny)")
            }
        }
    }
}
