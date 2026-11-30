"""Tests of check-implicit-state.sh, run as a copy in a folder of its own."""
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / "check-implicit-state.sh"
CORE = "NiruxCore/Sources/Core/Store.swift"


class CheckImplicitStateTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        (self.root / "scripts").mkdir()
        shutil.copy(SCRIPT, self.root / "scripts")
        self.write("Sources/Nirux/App.swift", "final class App {}\n")

    def write(self, path, text):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(textwrap.dedent(text))

    def check(self, *baseline):
        self.write("scripts/implicit-state-baseline.txt", "".join(line + "\n" for line in baseline))
        return subprocess.run([str(self.root / "scripts/check-implicit-state.sh")],
                              capture_output=True, text=True, timeout=120)

    def test_comments_and_strings_dont_count(self):
        self.write(CORE, '''\
            // FileManager.default, Date(), UUID(), Task { }
            /* URLSession.shared /* nonisolated(unsafe) */ ProcessInfo.processInfo */
            /// final class Box: @unchecked Sendable {}
            let rule = "@unchecked Sendable"
            let shown = "\\(rule) UUID() after an interpolation"
            let note = """
                NotificationCenter.default
                UserDefaults.standard
                """
            let raw = #"NSHomeDirectory() "Date.now" \\(Task.detached)"#
            let site = "https://example.com" // Date() and UUID() in a comment after a string
            _ = s.firstMatch(of: /"/); let y = "Date() inside"
            _ = s.firstMatch(of: #/".*UUID()/#)
            _ = s.firstMatch(of: /\\(UUID()\\)/)
            _ = flag ? #/UUID()/# : nil
            ''')
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_ternary_true_arm(self):
        self.write(CORE, '''\
            import Foundation
            let pattern = true ? /UUID()/ : /other()/
            func date(_ flag: Bool, _ fixed: Date) -> Date { flag ? .now : fixed }
            ''')
        self.write("NiruxCore/Sources/Core/Clock.swift", '''\
            import Foundation
            struct Clock { let now: Date }
            func read(_ clock: Clock?) -> Date? { clock?.now }
            ''')
        result = self.check(f".now {CORE} 1")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_counts_each_use_in_code_once(self):
        self.write(CORE, '''\
            import Foundation
            enum Stamp { case at(Date = Date()) }
            extension Task {}
            enum Plan { struct Task { let id: Int } }
            extension Plan { func make() -> Task { Task(id: 1) } }
            struct Clock { var running: Task<Void, Never> { fatalError() } }
            func start(manager: FileManager = .default) -> Task<Void, Never> { fatalError() }
            let optional: FileManager? = .default
            protocol Job: Sendable, Task {}
            func soon() -> Date { return .now }
            final class Runner: NSObject { func go() { Task {} } }
            final class Box: NSObject, @unchecked Sendable {
                nonisolated(unsafe) static var shared = UUID()
                lazy var started = Date.now
                func run() {
                    let path = "\\(FileManager.default.temporaryDirectory.path)"
                    try? Foundation.FileManager
                        .default
                        .removeItem(atPath: path)
                    _ = Date(timeIntervalSince1970: 0)
                    _ = "a quote".firstMatch(of: /"/); _ = UUID()
                    _ = path.firstMatch(of: /https?:\\/\\//); _ = UUID()
                    _ = path.firstMatch(of: /left open\\/
                    _ = UUID()
                    _ = flag ? /"/ : nil; _ = UUID()
                    _ = flag ? /"\\"/ : nil
                    _ = UUID()
                    _ = "an escaped quote".firstMatch(of: /"\\"/)
                    _ = UUID()
                    _ = Date(timeIntervalSinceNow: 60)
                    if let task = path as? Task<Void, Never> { _ = task }
                    switch path {
                    case "":
                        Task {}
                    case "now": Task {}
                    default: run(work: Task {})
                    }
                    _ = [path.isEmpty ? nil : Task {}, ["work": Task {}]] as [Any?]
                    stamp(at: .now)
                    _ = clock.now
                    let later = Date
                        .now
                    Task {_ = ProcessInfo.processInfo.environment}
                    Task(priority: .high) {}
                    _ = [Task<Void, Never> {}, Task<Result<Int, Error>, Never> {}, Task.detached {}, Task<Void, Never>.detached {}]
                    _ = [Date.init(), UUID.init(), FileManager.defaultManager()] as [Any]
                    _ = #"home: \\#(NSHomeDirectory())"#
                    #if DEBUG
                    _ = [URLSession.shared, UserDefaults.standard, NotificationCenter.default] as [Any]
                    #endif
                }
            }
            ''')
        self.write("Sources/Nirux/App.swift", '''\
            import Foundation
            final class App: @unchecked Sendable {
                nonisolated(unsafe) var folder = FileManager.default.temporaryDirectory
            }
            ''')
        result = self.check(
            f".now {CORE} 2",
            f"@unchecked {CORE} 1",
            "@unchecked Sources/Nirux/App.swift 1",
            f"Date() {CORE} 2",
            f"Date(timeIntervalSinceNow:) {CORE} 1",
            f"Date.now {CORE} 2",
            f"FileManager.default {CORE} 4",
            f"NSHomeDirectory() {CORE} 1",
            f"NotificationCenter.default {CORE} 1",
            f"ProcessInfo.processInfo {CORE} 1",
            f"Task {CORE} 10",
            f"Task.detached {CORE} 2",
            f"URLSession.shared {CORE} 1",
            f"UUID() {CORE} 8",
            f"UserDefaults.standard {CORE} 1",
            f"nonisolated(unsafe) {CORE} 1",
            "nonisolated(unsafe) Sources/Nirux/App.swift 1",
        )
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_a_rise_fails_and_shows_where(self):
        self.write(CORE, '''\
            import Foundation
            let home = FileManager
                .default.homeDirectoryForCurrentUser
            let temporary = FileManager.default.temporaryDirectory
            ''')
        self.write("Sources/Nirux/Lock.swift", "final class Lock: @unchecked Sendable {}\n")
        result = self.check(f"FileManager.default {CORE} 1", f"UUID() {CORE} 1")
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"{CORE} has 2 FileManager.default, 1 in the baseline:", result.stderr)
        self.assertIn(f"{CORE}:2:let home = FileManager", result.stderr)
        self.assertIn(f"{CORE}:4:let temporary", result.stderr)
        self.assertIn("Sources/Nirux/Lock.swift has 1 @unchecked, 0 in the baseline:", result.stderr)
        self.assertIn("Sources/Nirux/Lock.swift:1:final class Lock", result.stderr)
        self.assertIn("raise their counts", result.stderr)
        self.assertIn("docs/development.md lists what counts", result.stderr)
        self.assertIn("Lower the counts that fell", result.stderr)

    def test_a_fall_asks_to_lower_the_baseline(self):
        self.write(CORE, "import Foundation\nlet now = Date()\n")
        result = self.check(f"Date() {CORE} 2", f"UUID() {CORE} 1")
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"+Date() {CORE} 1", result.stderr)
        self.assertIn(f"-UUID() {CORE} 1", result.stderr)
        self.assertIn("Lower the counts that fell", result.stderr)
        self.assertNotIn("raise", result.stderr)

    def test_a_baseline_out_of_order_asks_to_rewrite_it(self):
        self.write(CORE, "import Foundation\nlet now = Date()\nlet id = UUID()\n")
        result = self.check(f"UUID() {CORE} 1", f"Date() {CORE} 1")
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"as the check counts it:\nDate() {CORE} 1\nUUID() {CORE} 1\n", result.stderr)

    def test_a_path_with_a_space_is_refused(self):
        self.write("NiruxCore/Sources/Core/My Store.swift", "let id = UUID()\n")
        result = self.check()
        self.assertEqual(result.returncode, 1)
        self.assertIn("My Store.swift: the counts are fields split on spaces", result.stderr)


if __name__ == "__main__":
    unittest.main()
