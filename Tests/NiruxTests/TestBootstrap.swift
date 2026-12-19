import Foundation
import XCTest
@testable import Nirux

private let windowAnimationsKey = "NSAutomaticWindowAnimationsEnabled"

/// Settings the whole test process needs whatever the screen's state, made
/// as the bundle loads, before its first test (Tests/NiruxTestBootstrap).
@_cdecl("NiruxTestBootstrapDidLoad")
func testBundleDidLoad() {
    XCTestObservationCenter.shared.addTestObserver(NativeNotificationIsolation())
    // With the display asleep (a locked Mac overnight), AppKit's window open
    // and close animations can stay stuck, each holding a GCD worker thread.
    // After about 70 of them GCD had no worker left: background work in the
    // tests timed out, then the first test awaiting a global queue or a
    // Swift task hung the run forever. The argument domain outranks every
    // saved preference and stays in memory.
    let defaults = UserDefaults.standard
    var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
    arguments[windowAnimationsKey] = false
    defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    // Terminals keep vsync, as in the app: with no display active, Ghostty
    // builds their surfaces without the display link all the same.

    // Ghostty keeps the environment as it found it at its first terminal (a
    // slice of libc's `environ` sized then: `ghostty_init` in Ghostty's
    // src/main_c.zig at 042b16b, the same on its main on 2026-11-10) and
    // reads it at every later one: an entry removed since leaves a null in it, and a variable
    // added can move the array, either crashing the next terminal
    // (EXC_BAD_ACCESS in ghostty_config_finalize). Tests change the
    // environment all along (NIRUX_STATE_DIR, the flow harness's HOME). So
    // Ghostty takes its copy here, before any test: the variables the flow
    // harness clears go first, and the array gets room for the ones tests
    // add, so it never moves; a test that adds and removes its own variables
    // only touches entries past Ghostty's copy.
    let environment = ProcessInfo.processInfo.environment
    let cleared = ["ZDOTDIR", "XDG_CONFIG_HOME", "RIPGREP_CONFIG_PATH", "CLAUDE_CONFIG_DIR"] + UIFlowHarness.gitHubLogin
        + environment.keys.filter { $0.hasPrefix("CLAUDE_CODE_") || $0.hasPrefix("GIT_") }
    cleared.forEach { unsetenv($0) }
    // gh finds no login, outside the flow harness's fake home too.
    let ghConfig = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-tests-gh-\(getpid())")
    try? FileManager.default.createDirectory(at: ghConfig, withIntermediateDirectories: true)
    setenv("GH_CONFIG_DIR", ghConfig.path, 1)
    // A test that sets no state folder of its own never gets the Mac's.
    if Persistence.stateDirectoryOverride() == nil {
        let state = FileManager.default.temporaryDirectory.appendingPathComponent("nirux-tests-state-\(getpid())")
        setenv("NIRUX_STATE_DIR", state.path, 1)
    }
    let room = (0..<64).map { "NIRUX_TESTS_ENVIRONMENT_ROOM_\($0)" }
    room.forEach { setenv($0, "", 1) }
    room.reversed().forEach { unsetenv($0) }
    MainActor.assumeIsolated { ghosttyRuntime = TerminalAppearance.makeController() }
}

/// Direct shell fixtures and UIFlowHarness share the process notifier.
private final class NativeNotificationIsolation: NSObject, XCTestObservation, Sendable {
    @MainActor private var availabilityBeforeTest = false

    func testCaseWillStart(_ testCase: XCTestCase) {
        onMain {
            self.availabilityBeforeTest = NiruxNotifier.shared.isAvailable
            NiruxNotifier.shared.isAvailable = false
        }
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        onMain { NiruxNotifier.shared.isAvailable = self.availabilityBeforeTest }
    }

    private func onMain(_ body: @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { body() }
        } else {
            DispatchQueue.main.sync { body() }
        }
    }
}

/// Keeps Ghostty's first terminal app, created at load (see above).
@MainActor private var ghosttyRuntime: AnyObject?

@MainActor
final class TestBootstrapTests: XCTestCase {
    /// Without the bootstrap (its constructor left out of the link, say), a
    /// run on a locked Mac hangs again.
    func testTheBootstrapRan() {
        XCTAssertNotNil(Persistence.stateDirectoryOverride(), "the Mac's own state")
        let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        XCTAssertEqual(arguments[windowAnimationsKey] as? Bool, false)
        XCTAssertEqual(UserDefaults.standard.object(forKey: windowAnimationsKey) as? Bool, false, "a lookup misses it")
    }
}
