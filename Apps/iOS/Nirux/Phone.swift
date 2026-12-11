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
    }

    private(set) var stage: Stage
    private let store: PhoneStore
    private var pairing: Task<Void, Never>?

    init(store: PhoneStore) {
        self.store = store
        do {
            stage = try store.load().map { .paired(PhoneLink($0.phone, key: $0.key)) } ?? .unpaired(note: nil)
        } catch {
            stage = .unpaired(note: "Nirux couldn’t read this iPhone’s pairing: \(error.localizedDescription) Reopen Nirux, or pair it again.")
        }
        #if DEBUG && targetEnvironment(simulator)
        // Why: the simulator has no camera; `-pairingLink nirux://pair?…` at launch scans that link.
        if case .unpaired = stage, let link = UserDefaults.standard.string(forKey: "pairingLink") {
            stage = .scanning
            scanned(link)
        }
        #endif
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
    /// the phone has no way to withdraw it.
    func cancel() {
        pairing?.cancel()
        let claimed = if case .waiting = stage { true } else { false }
        stage = .unpaired(note: claimed ? "Stopped here. On your Mac, choose Deny so this code can’t be allowed." : nil)
    }

    /// Unpairs here at once, then on the server when it can be reached.
    func unpair() async {
        guard case .paired(let link) = stage else { return }
        forget(note: nil)
        _ = try? await link.call { [device = link.phone.device] in try await $0.removeDevice(device) }
    }

    /// The server no longer knows this phone, or it was unpaired.
    func forget(note: String?) {
        store.delete()
        stage = .unpaired(note: note)
    }

    private func pair(_ code: NiruxCloud.PairingCode) {
        stage = .claiming
        pairing = Task { [store] in
            do {
                let key = try PhoneKey.make()
                let client = NiruxCloudClient(server: code.server, token: code.token)
                let end = try await client.pair(code, key: key.signer, name: UIDevice.current.name) { @MainActor shown in
                    guard !Task.isCancelled else { return }
                    self.stage = .waiting(code: shown)
                }
                guard !Task.isCancelled else { return }
                switch end {
                case .allowed:
                    let phone = NiruxCloud.PairedPhone(code)
                    let link = PhoneLink(phone, key: key.signer)
                    do {
                        try store.save(PhoneStore.Saved(phone: phone, keyData: key.data))
                    } catch {
                        // Why: unsaved, the key is lost with this screen; the Mac would list a phone nobody holds.
                        _ = try? await link.call { try await $0.removeDevice(phone.device) }
                        throw error
                    }
                    stage = .paired(link)
                case .denied: stage = .unpaired(note: "Your Mac denied this pairing.")
                case .expired: stage = .unpaired(note: "The code ran out, or your Mac cancelled it. Show a new code on your Mac, then scan it.")
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                stage = .unpaired(note: NiruxCloud.diagnosis(of: error, server: code.server))
            }
        }
    }
}
