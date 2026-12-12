import NiruxCore
import Observation
import UIKit

/// The phone's place with the server: unpaired, pairing, or paired.
@MainActor @Observable
final class Phone {
    enum Stage {
        case unpaired(note: String?)
        case scanning
        case claiming
        /// Claimed: the Mac shows this code beside Allow.
        case waiting(code: String)
        case paired(PhoneLink)

        /// Unpaired, with nothing to say.
        var isBare: Bool { if case .unpaired(note: .none) = self { true } else { false } }
    }

    private(set) var stage: Stage
    private let store: PhoneStore
    private var pairing: Task<Void, Never>?

    init(store: PhoneStore) {
        self.store = store
        stage = Self.read(store)
    }

    /// Reads the pairing again on coming back, once one couldn't be read:
    /// the Keychain may have been locked when Nirux started.
    func reread() {
        guard case .unpaired = stage else { return }
        let read = Self.read(store)
        if !read.isBare { stage = read }
    }

    private static func read(_ store: PhoneStore) -> Stage {
        do {
            return try store.load().map { .paired(PhoneLink($0.phone, key: $0.key)) } ?? .unpaired(note: nil)
        } catch {
            return .unpaired(
                note: "Nirux couldn’t read this iPhone’s pairing: \(error.localizedDescription) Reopen Nirux; "
                    + "before pairing again, remove this iPhone on your Mac, in Settings › Nirux Cloud › Devices."
            )
        }
    }

    func scan() {
        guard case .unpaired = stage else { return }
        stage = .scanning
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
        case .unpaired, .paired: return
        }
        pairing?.cancel()
        stage = .unpaired(note: claimed ? "Stopped here. \(Self.deny)" : nil)
    }

    private static let deny = "If your Mac asks to allow this iPhone, choose Deny; if it lists it under Devices, remove it there."

    /// Unpairs here at once, then on the server; when the server can't be
    /// told, says to remove the phone on the Mac, even over the scanner.
    func unpair() async {
        guard case .paired(let link) = stage else { return }
        forget(link, note: nil)
        do {
            _ = try await link.call { [device = link.phone.device] in try await $0.removeDevice(device) }
        } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
        } catch {
            switch stage {
            case .unpaired(note: .none), .scanning: break
            case .unpaired(note: .some), .claiming, .waiting, .paired: return
            }
            stage = .unpaired(
                note: "Unpaired here, but \(NiruxCloud.name(link.phone.server)) couldn’t be told: "
                    + "remove this iPhone on your Mac, in Settings › Nirux Cloud › Devices."
            )
        }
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
                stage = .unpaired(note: "\(NiruxCloud.phoneDiagnosis(of: error, server: code.server)) \(Self.deny)")
            }
        }
    }
}
