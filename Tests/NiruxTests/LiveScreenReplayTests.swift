import AppKit
import GhosttyKit
import GhosttyTerminal
import NiruxCore
import os
import XCTest
@testable import Nirux

@MainActor
final class LiveScreenReplayTests: XCTestCase {
    struct Event: Decodable {
        let k: String
        let off, n: Int?
        let t: Double
    }

    func testSyntheticProbeKit() async throws {
        guard let folder = ProcessInfo.processInfo.environment["NIRUX_LIVE_PROBES"] else {
            throw XCTSkip("Set NIRUX_LIVE_PROBES to the study’s synthetic probe-kit/out.")
        }
        let cases: [(String, NiruxCloud.Agent, Double, Double, String)] = [
            ("c1", .claude, 8, 22, "qz"), ("x1", .codex, 5.75, 15.75, "cx"), ("a1", .agy, 5, 16, "az")
        ]
        for (name, agent, start, end, tag) in cases {
            let url = URL(fileURLWithPath: folder).appending(path: name)
            let raw = try Data(contentsOf: url.appending(path: "raw.bin"))
            let events = try Data(contentsOf: url.appending(path: "events.jsonl")).split(separator: 10)
                .map { try JSONDecoder().decode(Event.self, from: $0) }.filter { $0.k == "out" }
            try await replay(events, raw, agent, start...end, tag)
        }
    }

    private func replay(_ events: [Event], _ raw: Data, _ agent: NiruxCloud.Agent, _ interval: ClosedRange<Double>, _ tag: String) async throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: 824, height: 544)
        let window = NSWindow(contentRect: rect, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let ready = OSAllocatedUnfairLock(initialState: false)
        let session = InMemoryTerminalSession(write: { data in
            if data == Data("\u{1B}[30;100R".utf8) { ready.withLock { $0 = true } }
        }, resize: { _ in })
        let terminal = TerminalView(frame: rect)
        terminal.controller = TerminalAppearance.makeController()
        terminal.configuration = TerminalSurfaceOptions(backend: .inMemory(session), workingDirectory: "/tmp")
        window.contentView?.addSubview(terminal)
        window.orderFront(nil)
        try await waitUntil("initial grid") { TerminalScreenText.activeSurface(session) != nil }
        let handle = try XCTUnwrap(TerminalScreenText.currentSurface(session))
        let size = ghostty_surface_size(handle)
        let scale = window.backingScaleFactor
        terminal.setFrameSize(NSSize(
            width: rect.width + CGFloat(100 - Int(size.columns)) * CGFloat(size.cell_width_px) / scale,
            height: rect.height + CGFloat(30 - Int(size.rows)) * CGFloat(size.cell_height_px) / scale
        ))
        try await waitUntil("probe grid \(ghostty_surface_size(handle))", timeout: 5) {
            session.receive("\u{1B}[999;999H\u{1B}[6n\u{1B}[H")
            return ready.withLock { $0 }
        }
        let surface = try XCTUnwrap(TerminalScreenText.activeSurface(session))
        var previous: LiveScreenText?
        var reads: [Double] = []
        var next = 0
        var updates = 0
        var costs: [Double] = []
        for t in stride(from: interval.lowerBound, through: interval.upperBound, by: 0.25) {
            while next < events.count, events[next].t <= t {
                let event = events[next]
                let off = try XCTUnwrap(event.off)
                session.receive(raw[off..<(off + (event.n ?? 0))])
                next += 1
            }
            XCTAssertTrue(session.waitForPendingOutput())
            let start = CFAbsoluteTimeGetCurrent()
            let screen = try XCTUnwrap(TerminalScreenText.strictActiveScreen(session, on: surface))
            reads.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            let frame = try XCTUnwrap(LiveScreenText(screen, agent: agent, after: previous), "\(agent) at \(t)")
            costs.append((CFAbsoluteTimeGetCurrent() - start) * 1000)
            if let previous, frame.text != previous.text { updates += 1 }
            XCTAssertFalse(frame.text.contains("STREAM please") || frame.text.contains("Do not use") || frame.text.contains("esc to"))
            previous = frame
        }
        XCTAssertTrue(previous?.text.contains(tag) == true)
        XCTAssertGreaterThan(updates, 10)
        let p95 = costs.count * 95 / 100
        print("\(agent) samples \(costs.count) changes \(updates) read p95 ms \(reads.sorted()[p95]) total p95 ms \(costs.sorted()[p95])")
    }
}
