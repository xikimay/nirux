import LocalAuthentication

enum OwnerCheck: Equatable {
    case confirmed, cancelled
    case failed(String)

    static func run(reason: String) async -> OwnerCheck {
        let context = LAContext()
        var unable: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &unable) else {
            return (unable as? LAError)?.code == .passcodeNotSet
                ? .failed(String(localized: "Set an iPhone passcode to approve pushes and merges."))
                : .failed(unable?.localizedDescription ?? String(localized: "This iPhone can’t confirm it’s you."))
        }
        do {
            _ = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return .confirmed
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            return .cancelled
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
