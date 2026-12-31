import Dispatch
import XCTest

/// Throwaway: a trap that prints nothing itself.
final class CrashReportProofTests: XCTestCase {
    func testSilentTrap() {
        dispatchPrecondition(condition: .onQueue(DispatchQueue(label: "proof")))
    }
}
