import NiruxCore
import XCTest
@testable import Nirux

func benchmark(_ name: String, expected: Int, _ run: () throws -> Int) rethrows {
    let warmup = try run()
    XCTAssertEqual(warmup, expected, name)
    var samples = [Double]()
    for _ in 0..<21 {
        let start = DispatchTime.now().uptimeNanoseconds
        let result = try autoreleasepool(invoking: run)
        samples.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
        XCTAssertEqual(result, expected, name)
    }
    samples.sort()
    print("NIRUX_PERF|\(name)|\(samples[10])|\(samples[19])")
}

final class PerformanceBenchmarkTests: XCTestCase {
    override func setUpWithError() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NIRUX_PERF_BENCH"] == "1")
    }

    func testFilters() {
        for prefix in ["sources", "développement"] {
            let paths = (0..<5000).map { "\(prefix)/project/module\(($0 * 977) % 37)/Feature\(($0 * 739) % 5000).swift" }
            let files = WorkspaceFileScanner.Files(paths)
            benchmark("Files · 5000 · \(prefix)", expected: paths.count) { files.matching("feat").count }
        }

        let note = String(repeating: "Les équipes vérifient la mise à jour dans la branche de travail. The team reviewed these changes, tests pass.\n", count: 12)
        let rules = (1...900).map { ProjectMemory.Rule(text: "Note \($0)\n" + note, lines: $0...$0) }
        let brief = ProjectMemory.RuleFile(url: URL(fileURLWithPath: "/sample"), label: "Brief", rules: rules)
        let knowledge = ProjectMemory.Knowledge(brief: brief, teamFiles: [], memory: nil)
        benchmark("Memory · 900 · miss", expected: 0) { ProjectMemory.entries(in: knowledge, text: "absent", scope: nil).count }
        benchmark("Memory · 900 · two terms", expected: rules.count) { ProjectMemory.entries(in: knowledge, text: "équipe test", scope: nil).count }
    }

    func testCheckpoints() throws {
        let before = (0..<600).map { "let before\($0) = values[\($0)]\n" }
        let after = before.indices.map { "let after\($0) = index[\($0)]\n" }
        let old = Data(before.joined().utf8)
        for stride in [1, 50] {
            let new = Data(before.indices.map { $0.isMultiple(of: stride) ? after[$0] : before[$0] }.joined().utf8)
            try benchmark("Checkpoint · 600 · \(600 / stride) changes", expected: stride == 1 ? 1 : 12) {
                try LocalCheckpoints.fileDiff(path: "source.swift", before: old, after: new)?.hunks.count ?? 0
            }
        }
    }

    func testJobLogs() {
        let prefix = "build\tRun suite\t2026-10-12T11:12:13.1234567Z "
        for passing in [false, true] {
            let noise = (0..<5000).map { i in
                if passing {
                    let line = prefix + "Test Case '-[Example.FooTests testValue\(i)]' "
                    return line + "started.\n" + line + "passed (0.020 seconds).\n"
                }
                return prefix + "[\(i)/9000] Compiling FeatureModule DocumentView\(i).swift with Swift compiler\n"
            }.joined()
            let log = Data((noise + prefix + "/repo/Sources/Thing.swift:33:1: error: cannot find 'value' in scope\n").utf8)
            benchmark("CI log · 5000 \(passing ? "tests" : "files")", expected: 1) {
                CITriage.findings(inFailedLog: log).first?.findings.compileErrors.count ?? 0
            }
        }
    }

    func testUsage() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let output = String(repeating: "Sample text module project number build output (return code 0). ", count: 320)
        func measureUsage<P: TranscriptLineParser>(_ agent: String, parser: P, events: KeyPath<P, [UsageEvent]>,
                                                   noise: String, event: (Int) -> String) throws {
            var data = Data()
            for index in 0..<1000 {
                data.append(contentsOf: "\(event(index))\n\(noise)\n".utf8)
            }
            try data.write(to: file)
            benchmark("Usage · \(agent) · 1000 events", expected: 1000) {
                var reader = TranscriptLineReader(path: file.path, parser: parser)
                guard reader.readAppended(budget: data.count + 1) else { return -1 }
                return reader.parser[keyPath: events].count
            }
        }
        try measureUsage("Claude", parser: ClaudeTranscriptUsageParser.recordingEvents(), events: \.events,
                         noise: #"{"type":"user","message":{"content":[{"type":"tool_result","content":"\#(output)"}]}}"#) { i in
            #"{"timestamp":"2026-10-25T12:33:21.456Z","cwd":"/repo","type":"assistant","message":{"id":"msg_\#(i)","model":"claude-opus-5","usage":{"input_tokens":800,"output_tokens":555},"content":[{"type":"text","text":"I checked file \#(i)."}]}}"#
        }
        try measureUsage("Codex", parser: CodexRolloutUsageParser(), events: \.events,
                         noise: #"{"type":"response_item","payload":{"type":"function_call_output","output":"\#(output)"}}"#) { _ in
            #"{"timestamp":"2026-10-25T12:33:21.456Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":8100,"output_tokens":141}}}}"#
        }
    }
}
