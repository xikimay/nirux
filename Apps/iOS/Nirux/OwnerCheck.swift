import LocalAuthentication

/// The owner's Face ID or passcode, asked before what can't be taken back.
enum OwnerCheck: Equatable {
    case confirmed, cancelled
    case failed(String)

    static func run(reason: String) async -> OwnerCheck {
        let context = LAContext()
        var unable: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &unable) else {
            return (unable as? LAError)?.code == .passcodeNotSet
                ? .failed("This iPhone has no passcode: set one to allow pushes and merges from it.")
                : .failed(unable?.localizedDescription ?? "This iPhone can’t confirm it’s you.")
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
