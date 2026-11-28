import AppKit
import WebKit
import XCTest
@testable import Nirux

/// The front editor's history in place of tabs (EditorColumn's History,
/// bridge.js's kept views): each show an item, ‹ › and ⌃- ⌃⇧- walking them
/// back as they showed; Keep in Row and Bring to Centre turn it into tabs
/// and back.
@MainActor
class EditorHistoryFlowTests: XCTestCase {
    /// DO NOT MERGE: the revert this class runs with (`zzMutant`), and the
    /// test that catches it.
    nonisolated class var mutant: String? { nil }
    nonisolated class var only: String? { nil }

    nonisolated override func setUpWithError() throws {
        try super.setUpWithError()
        zzMutant = Self.mutant
        if let only = Self.only, !name.contains(only) { throw XCTSkip("not the test of revert \(Self.mutant ?? "")") }
    }
    /// Back and forward show each item as it showed: rendered or source,
    /// its caret and scroll, its lines highlighted and named in the header,
    /// even for two items of one file. ⌃- and ⌃⇧- walk it while the front
    /// editor has the keyboard; in a terminal they are the shell's.
    func testBackAndForwardShowEachItemAsItShowed() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let shell = harness.shell
                let notes = harness.repo + "/notes.md"
                let code = harness.repo + "/code.swift"
                try ("# Notes\n\n" + (1...150).map { "Paragraph \($0).\n\n" }.joined()).write(toFile: notes, atomically: true, encoding: .utf8)
                try ("// code\n" + (2...120).map { "let line\($0) = \($0)\n" }.joined()).write(toFile: code, atomically: true, encoding: .utf8)
                let workspace = try XCTUnwrap(shell.activeWorkspace)
                shell.openInEditorColumn(path: notes)
                let editor = try XCTUnwrap(workspace.front?.editorColumn)
                let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
                XCTAssertEqual(UIFlowHarness.descendant(of: editor, as: EditorTabBar.self)?.isHidden, true)
                XCTAssertEqual(webView.frame.maxY, editor.header.frame.minY, "room left for the tab bar")
                XCTAssertEqual(editor.header.leadingButtons, [editor.backButton, editor.forwardButton])
                waitForView("rendered:Notes:0", in: webView, timeout: Self.firstLoad)
                UIFlowHarness.run("document.getElementById('markdown-view').scrollTop = 200", in: webView)

                shell.openInEditorColumn(path: code, line: 40, endLine: 42)
                waitForView("// code:caret 40:lines 40-42", in: webView)
                UIFlowHarness.run("\(Self.mainEditor).setPosition({ lineNumber: 41, column: 3 })", in: webView)
                shell.openInEditorColumn(path: code, line: 10, endLine: 12)
                waitForView("// code:caret 10:lines 10-12", in: webView)
                shell.openInEditorColumn(path: notes)
                waitForView("rendered:Notes:200", in: webView)
                UIFlowHarness.run("document.getElementById('markdown-view').scrollTop = 500", in: webView)
                editor.renderButton.performClick(nil)
                waitForView("# Notes:caret 1:no lines", in: webView)
                XCTAssertEqual(editor.history.items.map(\.path), [notes, code, code, notes])
                XCTAssertFalse(editor.forwardButton.isEnabled)

                editor.backButton.performClick(nil)
                waitForView("// code:caret 10:lines 10-12", in: webView)
                harness.press("-", keyCode: 0x1B, [.control])
                waitForView("// code:caret 41:lines 40-42", in: webView)
                XCTAssertEqual(editor.header.context, "Lines 40–42")
                harness.press("-", keyCode: 0x1B, [.control])
                waitForView("rendered:Notes:200", in: webView)
                XCTAssertFalse(editor.backButton.isEnabled)
                let app = NiruxApp()
                app.shell = shell
                app.mainWindow = harness.window
                XCTAssertNotNil(app.routeMainWindowKey(try Self.key("-", [.control], in: harness)), "⌃- with nothing behind was taken from the page")
                harness.press("_", keyCode: 0x1B, [.control, .shift])
                waitForView("// code:caret 41:lines 40-42", in: webView)
                editor.forwardButton.performClick(nil)
                editor.forwardButton.performClick(nil)
                waitForView("# Notes:caret 1:no lines", in: webView)
                XCTAssertFalse(editor.forwardButton.isEnabled)

                shell.focusColumnByIndex(0)
                shell.lastTypedAt = 0
                shell.openInEditorColumn(path: code, takeFocus: false)
                XCTAssertTrue(workspace.isFrontShown)
                let shown = editor.history.currentID
                harness.press("-", keyCode: 0x1B, [.control])
                XCTAssertEqual(editor.history.currentID, shown, "⌃- in the terminal walked the front editor back")
            }
        }
    }

    /// While back, a new show drops the items ahead and closes their tabs,
    /// but one with unsaved edits stays, which the header says. ⋯ lists the
    /// items, the latest first, and goes to the one picked; a switch to a
    /// tab (Save All's to a conflict) goes to its latest item. Past ten, the
    /// oldest go with their tabs.
    func testANewShowDropsTheItemsAheadButNotUnsavedOnes() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let paths = try ["a", "b", "c", "d", "e"].map { name in
                let path = harness.repo + "/\(name).txt"
                try "\(name)\n".write(toFile: path, atomically: true, encoding: .utf8)
                return path
            }
            let (a, b, c, d, e) = (paths[0], paths[1], paths[2], paths[3], paths[4])
            for path in [a, b, c] { shell.openInEditorColumn(path: path) }
            let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("c:caret 1:no lines", in: webView, timeout: Self.firstLoad)
            UIFlowHarness.run("\(Self.mainEditor).getModel().setValue('c, edited\\n')", in: webView)
            harness.waitUntil("the edit") { editor.unsavedPaths == [c] }
            XCTAssertEqual(editor.header.status?.text, "Unsaved")
            shell.openInEditorColumn(path: d)
            XCTAssertNil(editor.header.status)
            editor.walkHistory(.back)
            editor.walkHistory(.back)
            shell.openInEditorColumn(path: e)
            XCTAssertEqual(editor.history.items.map(\.path), [a, b, c, e])
            XCTAssertEqual(editor.openPaths, [a, b, c, e])

            let menu = editor.header.currentMenu()
            let titles = menu.items.map(\.title)
            let first = try XCTUnwrap(titles.firstIndex(of: "e.txt"))
            XCTAssertEqual(Array(titles[first..<(first + 4)]), ["e.txt", "c.txt · Unsaved", "b.txt", "a.txt"])
            XCTAssertEqual(menu.items[first].state, .on)
            menu.performActionForItem(at: first + 1)
            XCTAssertEqual(editor.activePath, c)
            XCTAssertEqual(editor.header.status?.text, "Unsaved")
            waitForView("c, edited:caret 1:no lines", in: webView)
            editor.switchTo(path: a)
            XCTAssertEqual(editor.history.current?.path, a)
            XCTAssertFalse(editor.backButton.isEnabled)

            // Past ten, the oldest go with their tabs, not the unsaved one.
            let more = try (1...9).map { index in
                let path = harness.repo + "/more\(index).txt"
                try "more \(index)\n".write(toFile: path, atomically: true, encoding: .utf8)
                return path
            }
            for path in more { shell.openInEditorColumn(path: path) }
            XCTAssertEqual(editor.history.items.map(\.path), [c] + more)
            XCTAssertEqual(Set(editor.openPaths), Set([c] + more))
        }
    }

    /// Keep in Row: the item on screen and those with unsaved edits become
    /// its tabs, under a tab bar again.
    func testKeepInRowKeepsTheItemOnScreenAndUnsavedOnesAsTabs() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let paths = try ["a", "b", "c"].map { name in
                let path = harness.repo + "/\(name).txt"
                try "\(name)\n".write(toFile: path, atomically: true, encoding: .utf8)
                return path
            }
            shell.openInEditorColumn(path: paths[0])
            shell.openInEditorColumn(path: paths[1])
            let front = try XCTUnwrap(workspace.front)
            let editor = try XCTUnwrap(front.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("b:caret 1:no lines", in: webView, timeout: Self.firstLoad)
            UIFlowHarness.run("\(Self.mainEditor).getModel().setValue('b, edited\\n')", in: webView)
            harness.waitUntil("the edit") { editor.unsavedPaths == [paths[1]] }
            editor.showDiffCollection(title: "Uncommitted Changes", paths: [harness.repo + "/README.md"], mode: .head)
            shell.openInEditorColumn(path: paths[2])

            XCTAssertTrue(shell.toggleColumnPlace(front, in: workspace))
            harness.waitUntil("the changes' tab gone with the others") { editor.diffGroupTabs.isEmpty && editor.openPaths.count == 2 }
            XCTAssertNil(workspace.front)
            XCTAssertEqual(editor.openPaths, [paths[1], paths[2]])
            XCTAssertEqual(editor.activePath, paths[2])
            XCTAssertEqual(editor.history.items, [])
            XCTAssertEqual(editor.header.leadingButtons, [])
            editor.layoutSubtreeIfNeeded()
            XCTAssertEqual(UIFlowHarness.descendant(of: editor, as: EditorTabBar.self)?.isHidden, false)
        }
    }

    /// Bring to Centre: a row editor's tabs become the history, in their
    /// order, the active one on screen, all of them; past ten, the next
    /// show drops the oldest with their tabs.
    func testBringToCentreTurnsTheTabsIntoTheHistory() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let paths = try (1...11).map { index in
                let path = harness.repo + "/t\(index).txt"
                try "t\(index)\n".write(toFile: path, atomically: true, encoding: .utf8)
                return path
            }
            let (column, editor) = try rowEditor(in: harness)
            for path in paths { shell.openInEditorColumn(path: path) }
            editor.switchTo(path: paths[1])

            XCTAssertTrue(shell.toggleColumnPlace(column, in: workspace))
            XCTAssertTrue(workspace.front === column)
            XCTAssertEqual(editor.history.items.map(\.path), paths)
            XCTAssertEqual(editor.history.current?.path, paths[1])
            XCTAssertEqual(editor.openPaths, paths)
            XCTAssertEqual(editor.header.leadingButtons, [editor.backButton, editor.forwardButton])
            editor.walkHistory(.forward)
            XCTAssertEqual(editor.activePath, paths[2])
            while editor.walkHistory(.forward) {}
            let next = harness.repo + "/next.txt"
            try "next\n".write(toFile: next, atomically: true, encoding: .utf8)
            shell.openInEditorColumn(path: next)
            XCTAssertEqual(editor.history.items.map(\.path), Array(paths[2...]) + [next])
            XCTAssertEqual(editor.openPaths, Array(paths[2...]) + [next])
        }
    }

    /// A group of changes keeps one tab as the column comes to the centre
    /// and goes back: one per title in front, one per kind in the row.
    func testChangesKeepOneTabAcrossTheRowAndTheCentre() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let file = harness.repo + "/file.txt"
            try "file\n".write(toFile: file, atomically: true, encoding: .utf8)
            let readme = [harness.repo + "/README.md"]
            let (column, editor) = try rowEditor(in: harness)
            editor.showDiffCollection(title: "Uncommitted Changes", paths: readme, mode: .head)
            shell.openInEditorColumn(path: file)

            XCTAssertTrue(shell.toggleColumnPlace(column, in: workspace))
            harness.waitUntil("the changes read, their tab renamed meanwhile") { editor.diffGroupTabs.values.allSatisfy { !$0.isLoading } }
            editor.showDiffCollection(title: "Uncommitted Changes", paths: readme, mode: .head)
            let groups = editor.history.items.map(\.path).filter(EditorColumn.isDiffGroupPath)
            XCTAssertEqual(groups.count, 2)
            XCTAssertEqual(Set(groups).count, 1, "the changes in two tabs in front")

            XCTAssertTrue(shell.toggleColumnPlace(column, in: workspace))
            shell.openInEditorColumn(path: file)
            editor.showDiffCollection(title: "Uncommitted Changes", paths: readme, mode: .head)
            let tabBar = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: EditorTabBar.self))
            XCTAssertEqual(tabBar.tabs.filter { EditorColumn.isDiffGroupPath($0.path) }.count, 1, "the changes in two tabs in the row")
        }
    }

    /// ⌘W in the front editor takes out the item on screen, the one behind
    /// it showing; its tab closes once no item shows it, asking first about
    /// unsaved edits. A show of what is on screen is the same item.
    func testCommandWTakesOutTheItemOnScreen() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let shell = harness.shell
                let a = harness.repo + "/a.txt"
                let b = harness.repo + "/b.txt"
                try (1...60).map { "a\($0)\n" }.joined().write(toFile: a, atomically: true, encoding: .utf8)
                try "b\n".write(toFile: b, atomically: true, encoding: .utf8)
                shell.openInEditorColumn(path: a, line: 10, endLine: 12)
                shell.openInEditorColumn(path: a, line: 10, endLine: 12)
                let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
                XCTAssertEqual(editor.history.items.count, 1)
                shell.openInEditorColumn(path: b)
                shell.openInEditorColumn(path: a, line: 40, endLine: 42)
                let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
                waitForView("a1:caret 40:lines 40-42", in: webView, timeout: Self.firstLoad)

                harness.press("w", keyCode: 0x0D, .command)
                XCTAssertEqual(editor.history.items.map(\.path), [a, b])
                XCTAssertEqual(editor.activePath, b)
                XCTAssertEqual(editor.openPaths, [a, b])
                harness.press("w", keyCode: 0x0D, .command)
                XCTAssertEqual(editor.history.items.map(\.path), [a])
                XCTAssertEqual(editor.openPaths, [a])
                waitForView("a1:caret 10:lines 10-12", in: webView)

                UIFlowHarness.run("\(Self.mainEditor).getModel().setValue('a, edited\\n')", in: webView)
                harness.waitUntil("the edit") { editor.unsavedPaths == [a] }
                var asked: [[String]] = []
                editor.askAboutUnsavedEdits = { paths in
                    asked.append(paths)
                    return asked.count == 1 ? .cancel : .discard
                }
                harness.press("w", keyCode: 0x0D, .command)
                XCTAssertEqual(asked, [[a]])
                XCTAssertEqual(editor.history.items.map(\.path), [a])
                harness.press("w", keyCode: 0x0D, .command)
                XCTAssertEqual(editor.history.items, [])
                XCTAssertEqual(editor.openPaths, [])
            }
        }
    }

    /// A file's diff and groups of changes are items too, back as they
    /// showed and where they were scrolled, a group per title; a diff shown
    /// over an item behind keeps the items ahead. ⋯ names the item on
    /// screen as it shows now.
    func testDiffsComeBackAsTheyShowed() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let readme = harness.repo + "/README.md"
            let other = harness.repo + "/other.txt"
            try ("# Flow\n\n" + (1...400).map { "Line \($0).\n" }.joined()).write(toFile: readme, atomically: true, encoding: .utf8)
            try "other\n".write(toFile: other, atomically: true, encoding: .utf8)
            shell.openInEditorColumn(path: readme)
            let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("rendered:Flow:0", in: webView, timeout: Self.firstLoad)
            shell.openInEditorColumn(path: other)
            editor.showDiff(path: other)
            harness.waitUntil("the diff of other.txt") { editor.diffActivePath == other }
            editor.toggleDiff()
            XCTAssertEqual(tickedTitle(in: editor), "other.txt")
            editor.toggleDiff()
            harness.waitUntil("the diff of other.txt again") { editor.diffActivePath == other }
            editor.showDiff(path: readme)
            harness.waitUntil("the diff of README.md") { editor.diffActivePath == readme }
            scrollDiffs(to: 500, in: webView)
            XCTAssertEqual(editor.history.items.map(\.path), [readme, other, other, readme])
            editor.showDiffCollection(title: "Uncommitted Changes", paths: [readme], mode: .head)
            scrollDiffs(to: 700, in: webView)
            editor.showDiffCollection(title: "Since Lunch", paths: [readme], mode: .head)
            XCTAssertEqual(editor.header.title, "Since Lunch")

            editor.walkHistory(.back)
            XCTAssertEqual(editor.header.title, "Uncommitted Changes")
            UIFlowHarness.waitForAnswer("the changes where they were", to: Self.diffTop, in: webView) { $0 == "700" }
            editor.walkHistory(.back)
            harness.waitUntil("README.md's diff again") { editor.diffActivePath == readme }
            UIFlowHarness.waitForAnswer("README.md's diff where it was", to: Self.diffTop, in: webView) { $0 == "500" }
            editor.walkHistory(.back)
            harness.waitUntil("other.txt's diff again") { editor.diffActivePath == other }
            editor.walkHistory(.back)
            XCTAssertNil(editor.view(of: other).diff)
            waitForView("other:caret 1:no lines", in: webView)
            editor.walkHistory(.back)
            waitForView("rendered:Flow:0", in: webView)
        }
    }

    /// Each checkpoint shown is an item of its own.
    func testEachCheckpointIsAnItem() throws {
        try UIFlowHarness.run { harness in
            harness.shell.openInEditorColumn(path: harness.repo + "/README.md")
            let editor = try XCTUnwrap(harness.shell.activeWorkspace?.front?.editorColumn)
            let file = try XCTUnwrap(LocalCheckpoints.fileDiff(path: "A.swift", before: Data("let a = 1\n".utf8), after: Data("let a = 2\n".utf8)))
            editor.showCheckpointDiff(LocalCheckpoints.Diff(warning: nil, notes: [], files: [file]), title: "Since the first")
            editor.showCheckpointDiff(LocalCheckpoints.Diff(warning: nil, notes: [], files: []), title: "Since the second")
            editor.walkHistory(.back)
            XCTAssertEqual(editor.header.title, "Since the first")
            XCTAssertEqual(editor.history.items.count, 3)
        }
    }

    /// A diff that couldn't show leaves no item of its own when the item
    /// behind it shows the same, and the items ahead stay, as they do for
    /// changes that couldn't be read; changes read, or a diff that failed
    /// over another file, which showed, drop them.
    func testADiffThatFailsLeavesNoItem() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let outside = folder + "/outside.txt"
        let other = folder + "/other.txt"
        try "outside\n".write(toFile: outside, atomically: true, encoding: .utf8)
        try "other\n".write(toFile: other, atomically: true, encoding: .utf8)
        try UIFlowHarness.run { harness in
            let inside = harness.repo + "/inside.txt"
            try "inside\n".write(toFile: inside, atomically: true, encoding: .utf8)
            harness.shell.openInEditorColumn(path: outside)
            harness.shell.openInEditorColumn(path: inside)
            let editor = try XCTUnwrap(harness.shell.activeWorkspace?.front?.editorColumn)
            editor.walkHistory(.back)
            var toasts = harness.shell.toastGeneration
            editor.showDiff(path: outside)
            harness.waitUntil("the refusal") { harness.shell.toastGeneration > toasts }
            XCTAssertEqual(editor.history.items.map(\.path), [outside, inside])
            XCTAssertEqual(editor.history.current?.path, outside)
            XCTAssertNil(editor.history.current?.view.diff)

            toasts = harness.shell.toastGeneration
            editor.showDiffCollection(title: "Outside", paths: [outside], mode: .head)
            harness.waitUntil("the changes unread") { harness.shell.toastGeneration > toasts }
            XCTAssertEqual(editor.history.items.map(\.path), [outside, inside])
            XCTAssertEqual(editor.history.current?.path, outside)

            editor.showDiffCollection(title: "Changes", paths: [harness.repo + "/README.md"], mode: .head)
            harness.waitUntil("the changes read") { editor.diffGroupTabs.values.allSatisfy { !$0.isLoading } }
            let changes = try XCTUnwrap(editor.activePath)
            XCTAssertEqual(editor.history.items.map(\.path), [outside, changes])

            toasts = harness.shell.toastGeneration
            editor.showDiff(path: other)
            harness.waitUntil("the refusal") { harness.shell.toastGeneration > toasts }
            XCTAssertEqual(editor.history.items.map(\.path), [outside, changes, other])
            XCTAssertEqual(editor.openPaths, [outside, other])
        }
    }

    /// The lines an item showed follow edits made above them while it is
    /// away, its caret with them.
    func testAnItemsLinesFollowEditsMadeAboveThem() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let code = harness.repo + "/code.swift"
            let other = harness.repo + "/other.txt"
            let lines = "// code\n" + (2...120).map { "let line\($0) = \($0)\n" }.joined()
            try lines.write(toFile: code, atomically: true, encoding: .utf8)
            try "other\n".write(toFile: other, atomically: true, encoding: .utf8)
            shell.openInEditorColumn(path: code, line: 10, endLine: 12)
            let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("// code:caret 10:lines 10-12", in: webView, timeout: Self.firstLoad)
            shell.openInEditorColumn(path: code, line: 40, endLine: 42)
            waitForView("// code:caret 40:lines 40-42", in: webView)
            UIFlowHarness.run("\(Self.mainEditor).getModel().applyEdits([{ range: new monaco.Range(1, 1, 1, 1), text: 'x\\n'.repeat(5) }])", in: webView)
            harness.waitUntil("the lines moved") { editor.header.context == "Lines 45–47" }
            harness.waitUntil("⋯ to name the lines away where they went") { menuTitles(editor).contains("code.swift · Lines 15–17 · Unsaved") }

            editor.walkHistory(.back)
            waitForView("x:caret 15:lines 15-17", in: webView)
            harness.waitUntil("the header to name them") { editor.header.context == "Lines 15–17" }
            XCTAssertEqual(tickedTitle(in: editor), "code.swift · Lines 15–17 · Unsaved")

            // A line added at the start of the first, as the highlight takes it.
            editor.walkHistory(.forward)
            waitForView("x:caret 45:lines 45-47", in: webView)
            UIFlowHarness.run("\(Self.mainEditor).getModel().applyEdits([{ range: new monaco.Range(15, 1, 15, 1), text: '\\n' }])", in: webView)
            editor.walkHistory(.back)
            waitForView("x:caret 16:lines 16-18", in: webView)

            // An edit in them ends them, as on screen.
            editor.walkHistory(.forward)
            UIFlowHarness.run("\(Self.mainEditor).getModel().applyEdits([{ range: new monaco.Range(17, 1, 17, 4), text: 'var' }])", in: webView)
            harness.waitUntil("⋯ to drop the lines away") { menuTitles(editor).contains("code.swift · Unsaved") }
            editor.walkHistory(.back)
            waitForView("x:caret 16:no lines", in: webView)
            harness.waitUntil("the header to drop them") { editor.header.context == "" }
        }
    }

    /// Lines an agent showed before it wrote them come back as asked once
    /// it writes them, as on screen: back on screen by then, the caret goes
    /// to them when it was still where the open put it; away, they are
    /// there once back.
    func testLinesShownBeforeTheyAreWrittenComeBackAsAsked() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let early = harness.repo + "/early.swift"
            let late = harness.repo + "/late.swift"
            let other = harness.repo + "/other.txt"
            let lines = (1...130).map { "let line\($0) = \($0)\n" }.joined()
            let short = lines.split(separator: "\n").prefix(80).map { $0 + "\n" }.joined()
            for path in [early, late] { try short.write(toFile: path, atomically: true, encoding: .utf8) }
            try "other\n".write(toFile: other, atomically: true, encoding: .utf8)
            shell.openInEditorColumn(path: early, line: 100, endLine: 120)
            let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("let line1 = 1:caret 81:lines 81-81", in: webView, timeout: Self.firstLoad)
            // Shown again without them, the file's highlight goes.
            shell.openInEditorColumn(path: early)
            waitForView("let line1 = 1:caret 81:no lines", in: webView)
            editor.walkHistory(.back)
            waitForView("let line1 = 1:caret 81:lines 81-81", in: webView)
            try lines.write(toFile: early, atomically: true, encoding: .utf8)
            waitForLongFiles(1, in: editor, webView)
            waitForView("let line1 = 1:caret 100:lines 100-120", in: webView)

            shell.openInEditorColumn(path: late, line: 100, endLine: 120)
            waitForView("let line1 = 1:caret 81:lines 81-81", in: webView)
            shell.openInEditorColumn(path: other)
            try lines.write(toFile: late, atomically: true, encoding: .utf8)
            waitForLongFiles(2, in: editor, webView)
            harness.waitUntil("⋯ to name the lines written") { menuTitles(editor).contains("late.swift · Lines 100–120") }
            editor.walkHistory(.back)
            waitForView("let line1 = 1:caret 81:lines 100-120", in: webView)
            harness.waitUntil("the header to name them") { editor.header.context == "Lines 100–120" }
        }
    }

    /// Waits for the page to hold `count` files of more than 130 lines.
    private func waitForLongFiles(_ count: Int, in editor: EditorColumn, _ webView: WKWebView, file: StaticString = #filePath, line: UInt = #line) {
        let script = "String(monaco.editor.getModels().filter(function (m) { return m.getLineCount() > 130; }).length)"
        UIFlowHarness.waitForAnswer("\(count) files read again", to: script, in: webView, file: file, line: line) {
            editor.resumeFileWatch()
            return $0 == String(count)
        }
    }

    /// A file an agent writes again while an item of it is away keeps its
    /// lines and caret as asked, and edits made after still move them.
    func testAnItemKeepsItsLinesWhenItsFileIsWrittenAgain() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let code = harness.repo + "/code.swift"
            let other = harness.repo + "/other.txt"
            let lines = "// code\n" + (2...120).map { "let line\($0) = \($0)\n" }.joined()
            try lines.write(toFile: code, atomically: true, encoding: .utf8)
            try "other\n".write(toFile: other, atomically: true, encoding: .utf8)
            shell.openInEditorColumn(path: code, line: 10, endLine: 12)
            let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("// code:caret 10:lines 10-12", in: webView, timeout: Self.firstLoad)
            shell.openInEditorColumn(path: other)
            try ("// v2\n" + "\n\n\n\n" + lines).write(toFile: code, atomically: true, encoding: .utf8)
            UIFlowHarness.waitForAnswer("the file read again", to: "monaco.editor.getModels().some(function (m) { return m.getLineContent(1) === '// v2'; }) ? 'yes' : 'no'", in: webView) {
                editor.resumeFileWatch()
                return $0 == "yes"
            }
            shell.openInEditorColumn(path: code)
            waitForView("// v2:caret 10:no lines", in: webView)
            UIFlowHarness.run("\(Self.mainEditor).getModel().applyEdits([{ range: new monaco.Range(1, 1, 1, 1), text: 'x\\n'.repeat(3) }])", in: webView)

            editor.walkHistory(.back)
            editor.walkHistory(.back)
            waitForView("x:caret 13:lines 13-15", in: webView)
        }
    }

    /// Edits the page made that Swift hasn't heard of yet are never lost:
    /// an item dropped right after them, or a tab Keep in Row closes, stays,
    /// its file unsaved.
    func testEditsSwiftHasNotHeardOfAreNeverDropped() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let paths = try ["a", "x", "k", "m"].map { name in
                let path = harness.repo + "/\(name).txt"
                try "\(name)\n".write(toFile: path, atomically: true, encoding: .utf8)
                return path
            }
            let (a, x, k, m) = (paths[0], paths[1], paths[2], paths[3])
            shell.openInEditorColumn(path: a)
            shell.openInEditorColumn(path: x)
            let editor = try XCTUnwrap(workspace.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("x:caret 1:no lines", in: webView, timeout: Self.firstLoad)

            // The edit, then a walk back and an agent's show, before Swift hears of it.
            webView.evaluateJavaScript("\(Self.mainEditor).getModel().setValue('x, edited\\n')")
            editor.walkHistory(.back)
            shell.openInEditorColumn(path: k, takeFocus: false)
            harness.waitUntil("x back, unsaved") { editor.history.items.map(\.path) == [a, x, k] && editor.unsavedPaths == [x] }
            waitForModel(holding: "x, edited\n", in: webView)

            // The edit, then an agent's show and Keep in Row.
            waitForView("k:caret 1:no lines", in: webView)
            webView.evaluateJavaScript("\(Self.mainEditor).getModel().setValue('k, edited\\n')")
            shell.openInEditorColumn(path: m, takeFocus: false)
            XCTAssertTrue(shell.toggleColumnPlace(try XCTUnwrap(workspace.front), in: workspace))
            harness.waitUntil("k a tab, unsaved") { Set(editor.openPaths) == [x, k, m] && Set(editor.unsavedPaths) == [x, k] }
            waitForModel(holding: "k, edited\n", in: webView)
        }
    }

    /// A tab shown again while its close waits on the page keeps the edits
    /// the page holds.
    func testATabShownAgainWhileItClosesKeepsItsEdits() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let paths = try ["a", "x", "k"].map { name in
                let path = harness.repo + "/\(name).txt"
                try "\(name)\n".write(toFile: path, atomically: true, encoding: .utf8)
                return path
            }
            let (a, x, k) = (paths[0], paths[1], paths[2])
            shell.openInEditorColumn(path: a)
            shell.openInEditorColumn(path: x)
            let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            waitForView("x:caret 1:no lines", in: webView, timeout: Self.firstLoad)
            webView.evaluateJavaScript("\(Self.mainEditor).getModel().setValue('x, edited\\n')")
            editor.walkHistory(.back)
            shell.openInEditorColumn(path: k, takeFocus: false)
            shell.openInEditorColumn(path: x, takeFocus: false)
            harness.waitUntil("x unsaved") { editor.unsavedPaths == [x] }
            waitForModel(holding: "x, edited\n", in: webView)
            XCTAssertEqual(editor.history.current?.path, x)
        }
    }

    /// A diff left before it loads still drops the items its show held
    /// back; one that then fails on a walk back to it leaves its item
    /// without it, so it isn't asked again.
    func testADiffLeftBeforeItLoadsSettlesItsItem() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        let outside = folder + "/outside.txt"
        try "outside\n".write(toFile: outside, atomically: true, encoding: .utf8)
        try UIFlowHarness.run { harness in
            let a = harness.repo + "/a.txt"
            let b = harness.repo + "/b.txt"
            for path in [a, b] { try "\((path as NSString).lastPathComponent)\n".write(toFile: path, atomically: true, encoding: .utf8) }
            harness.shell.openInEditorColumn(path: a)
            harness.shell.openInEditorColumn(path: b)
            let editor = try XCTUnwrap(harness.shell.activeWorkspace?.front?.editorColumn)
            editor.walkHistory(.back)
            editor.showDiff(path: outside)
            editor.walkHistory(.back)
            harness.waitUntil("the items it held back dropped") { editor.history.items.map(\.path) == [a, outside] }
            XCTAssertEqual(editor.history.current?.path, a)

            let toasts = harness.shell.toastGeneration
            editor.walkHistory(.forward)
            harness.waitUntil("its diff refused") { harness.shell.toastGeneration > toasts }
            XCTAssertEqual(editor.history.current?.path, outside)
            XCTAssertNil(editor.history.current?.view.diff)
        }
    }

    /// A diff in Monaco's viewer (a draft's) comes back where it was left.
    func testADraftsDiffComesBackWhereItWasLeft() throws {
        try UIFlowHarness.run { harness in
            let folder = harness.repo + "/nirux-draft-history"
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            let draft = folder + "/reply.md"
            let other = harness.repo + "/other.txt"
            try (1...200).map { "Line \($0).\n" }.joined().write(toFile: draft, atomically: true, encoding: .utf8)
            try "other\n".write(toFile: other, atomically: true, encoding: .utf8)
            let shell = harness.shell
            shell.openInEditorColumn(path: draft)
            let editor = try XCTUnwrap(shell.activeWorkspace?.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            editor.showDiff(path: draft)
            harness.waitUntil("the draft's diff", timeout: Self.firstLoad) { editor.diffViewer == "monaco" }
            let scroll = "(function () { var e = monaco.editor.getDiffEditors()[0].getModifiedEditor(); e.setScrollTop(600); return String(Math.round(e.getScrollTop())); })()"
            UIFlowHarness.waitForAnswer("the diff scrolled", to: scroll, in: webView) { $0 == "600" }
            shell.openInEditorColumn(path: other)
            waitForView("other:caret 1:no lines", in: webView)
            editor.walkHistory(.back)
            harness.waitUntil("the draft's diff again") { editor.diffViewer == "monaco" }
            UIFlowHarness.waitForAnswer("the diff where it was", to: Self.monacoDiffTop, in: webView) { $0 == "600" }
        }
    }

    /// An editor column of the row, focused.
    private func rowEditor(in harness: UIFlowHarness) throws -> (ColumnState, EditorColumn) {
        let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
        workspace.addEditorColumn(workspaceCwd: harness.repo)
        let column = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex])
        let editor = try XCTUnwrap(column.editorColumn)
        harness.shell.wireEditor(editor)
        harness.shell.relayout(animated: false)
        return (column, editor)
    }

    private static func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags, in harness: UIFlowHarness) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: harness.window.windowNumber, context: nil, characters: characters,
            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0x1B
        ))
    }

    private func menuTitles(_ editor: EditorColumn) -> [String] {
        editor.header.currentMenu().items.map(\.title)
    }

    /// Waits for a file of the page to hold `text`.
    private func waitForModel(holding text: String, in webView: WKWebView, file: StaticString = #filePath, line: UInt = #line) {
        let literal = String(decoding: (try? JSONSerialization.data(withJSONObject: text, options: .fragmentsAllowed)) ?? Data(), as: UTF8.self)
        let script = "monaco.editor.getModels().some(function (m) { return m.getValue() === \(literal); }) ? 'yes' : 'no'"
        UIFlowHarness.waitForAnswer("a file holding \(text.debugDescription)", to: script, in: webView, file: file, line: line) { $0 == "yes" }
    }

    private static let monacoDiffTop = "String(Math.round(monaco.editor.getDiffEditors()[0].getModifiedEditor().getScrollTop()))"

    /// ⋯'s title of the item on screen.
    private func tickedTitle(in editor: EditorColumn) -> String? {
        editor.header.currentMenu().items.first { $0.state == .on }?.title
    }

    /// Scrolls the diffs on screen to `top` once they are that long.
    private func scrollDiffs(to top: Int, in webView: WKWebView, file: StaticString = #filePath, line: UInt = #line) {
        let script = "(function () { var r = document.getElementById('pierre-diff'); r.scrollTop = \(top); return String(Math.round(r.scrollTop)); })()"
        UIFlowHarness.waitForAnswer("the diffs scrolled to \(top)", to: script, in: webView, timeout: Self.firstLoad, file: file, line: line) {
            $0 == String(top)
        }
    }

    /// A test's first wait on the page: Monaco's first load, on a busy runner.
    private static let firstLoad: TimeInterval = 30

    private static let diffTop = "String(Math.round(document.getElementById('pierre-diff').scrollTop))"

    private static let mainEditor = "monaco.editor.getEditors().filter(function (e) { return e.getContainerDomNode().id === 'editor'; })[0]"

    /// "rendered:<first heading>:<scroll>" for the reading view, else
    /// "<first line>:caret <line>:lines <first>-<last>" ("no lines").
    private static let shownView = """
        (function () {
          var reading = document.getElementById('markdown-view');
          if (getComputedStyle(reading).display !== 'none') {
            var heading = reading.querySelector('h1');
            return 'rendered:' + (heading ? heading.textContent : '') + ':' + Math.round(reading.scrollTop);
          }
          var e = \(mainEditor);
          var m = e && e.getModel();
          if (!m || getComputedStyle(document.getElementById('editor')).display === 'none') return '';
          var shown = m.getAllDecorations().filter(function (d) { return d.options.className === 'nirux-shown-range'; })[0];
          return [m.getLineContent(1), 'caret ' + e.getPosition().lineNumber,
            shown ? 'lines ' + shown.range.startLineNumber + '-' + shown.range.endLineNumber : 'no lines'].join(':');
        })()
        """

    private func waitForView(
        _ expected: String, in webView: WKWebView, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line
    ) {
        UIFlowHarness.waitForAnswer("the page to show \(expected)", to: Self.shownView, in: webView, timeout: timeout, file: file, line: line) {
            $0 == expected
        }
    }
}
// DO NOT MERGE: one class per revert; each must fail, the base classes pass.
final class ZZ_r1a: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r1a" }
    override nonisolated class var only: String? { "testEditsSwiftHasNotHeardOfAreNeverDropped" }
}
final class ZZ_r1b: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r1b" }
    override nonisolated class var only: String? { "testEditsSwiftHasNotHeardOfAreNeverDropped" }
}
final class ZZ_r1c: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r1c" }
    override nonisolated class var only: String? { "testEditsSwiftHasNotHeardOfAreNeverDropped" }
}
final class ZZ_r1d: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r1d" }
    override nonisolated class var only: String? { "testATabShownAgainWhileItClosesKeepsItsEdits" }
}
final class ZZ_r1e: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r1e" }
    override nonisolated class var only: String? { "testKeepInRowKeepsTheItemOnScreenAndUnsavedOnesAsTabs" }
}
final class ZZ_r2a: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r2a" }
    override nonisolated class var only: String? { "testADiffLeftBeforeItLoadsSettlesItsItem" }
}
final class ZZ_r2b: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r2b" }
    override nonisolated class var only: String? { "testADiffLeftBeforeItLoadsSettlesItsItem" }
}
final class ZZ_r4a: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "r4a" }
    override nonisolated class var only: String? { "testAnItemsLinesFollowEditsMadeAboveThem" }
}
final class ZZ_q1: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "q1" }
    override nonisolated class var only: String? { "testEditsSwiftHasNotHeardOfAreNeverDropped" }
}
final class ZZ_q2: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "q2" }
    override nonisolated class var only: String? { "testAnItemsLinesFollowEditsMadeAboveThem" }
}
final class ZZ_q3: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "q3" }
    override nonisolated class var only: String? { "testAnItemsLinesFollowEditsMadeAboveThem" }
}
final class ZZ_q4: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "q4" }
    override nonisolated class var only: String? { "testLinesShownBeforeTheyAreWrittenComeBackAsAsked" }
}
final class ZZ_q5: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "q5" }
    override nonisolated class var only: String? { "testADraftsDiffComesBackWhereItWasLeft" }
}
final class ZZ_q6: EditorHistoryFlowTests {
    override nonisolated class var mutant: String? { "q6" }
    override nonisolated class var only: String? { "testADraftsDiffComesBackWhereItWasLeft" }
}
