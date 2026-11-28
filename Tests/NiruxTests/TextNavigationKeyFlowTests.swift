import AppKit
import WebKit
import XCTest
@testable import Nirux

/// Cmd+Arrow in an editor or browser column, through the app's key
/// interceptor and menu bar: it edits the text that has the keyboard,
/// and Control+Cmd+Arrow still navigates from there, as does Cmd+Arrow
/// with the editor's caret already at that edge. A focused editor column
/// has the keyboard; an agent's open brings the front editor up without it.
@MainActor
final class TextNavigationKeyFlowTests: XCTestCase {
    private enum Arrow: UInt16 {
        case left = 0x7B, right = 0x7C, down = 0x7D, up = 0x7E

        var character: Int {
            switch self {
            case .left: NSLeftArrowFunctionKey
            case .right: NSRightArrowFunctionKey
            case .down: NSDownArrowFunctionKey
            case .up: NSUpArrowFunctionKey
            }
        }
    }

    func testCommandArrowsEditTheEditorText() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                let (editor, webView) = try openEditorWithKeyboard(in: harness)
                let editorIndex = workspace.focusedIndex

                press(.right, [.command], in: harness)
                press(.left, [.command, .shift], in: harness)
                waitForSelection("# Flow", in: editor, harness: harness)
                press(.down, [.command], in: harness)
                press(.up, [.command, .shift], in: harness)
                waitForSelection("# Flow\n\nEdited.\n", in: editor, harness: harness)

                // Control+Cmd+Arrow navigates from the text, and back: the
                // editor column takes the keyboard as it gets the focus.
                press(.left, [.command, .control], in: harness)
                XCTAssertEqual(workspace.focusedIndex, editorIndex - 1)
                press(.right, [.command, .control], in: harness)
                XCTAssertEqual(workspace.focusedIndex, editorIndex)
                XCTAssertIdentical(harness.window.firstResponder, webView)
            }
        }
    }

    /// Cmd+Left at column 1 and Cmd+Right at the line end leave the editor
    /// for the column beside, from the first press once there is one.
    /// Before the edge, they move the caret; with a
    /// selection, held down or with Shift, they stay in the text. With no
    /// workspace above, Cmd+Up on the first line moves the caret as it
    /// always did, and a late edge key never moves the keyboard from where
    /// it went.
    func testCommandLeftAndRightLeaveTheEditorAtTheLineEdge() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                // One workspace below, none above.
                harness.shell.addWorkspace(title: "below", cwd: harness.repo)
                harness.shell.switchToWorkspace(try XCTUnwrap(harness.shell.workspaces.firstIndex { $0 === workspace }))
                XCTAssertNil(harness.shell.workspaceStore.adjacentWorkspaceIndex(delta: -1), "a workspace above")
                XCTAssertNotNil(harness.shell.workspaceStore.adjacentWorkspaceIndex(delta: 1), "no workspace below")
                let (editor, webView) = try openEditorWithKeyboard(in: harness)
                let editorIndex = workspace.focusedIndex
                var edgeKeys: [EditorColumn.TextEdge] = []
                let navigate = editor.onTextEdgeKey
                editor.onTextEdgeKey = { edge in
                    edgeKeys.append(edge)
                    navigate?(edge)
                }
                moveCaretToTheDocumentStart(in: harness)
                waitForCaret("1:1", in: webView)

                // In the last column, Cmd+Right at the line end stays in
                // the text. Once a column is added on the right, the first
                // press leaves: the app tells the page before each key.
                press(.right, [.command], in: harness)
                waitForCaret("1:7", in: webView)
                press(.right, [.command], in: harness)
                press(.left, [.command, .shift], in: harness)
                waitForSelection("# Flow", in: editor, harness: harness)
                XCTAssertEqual(edgeKeys, [], "Cmd+Right with no column on the right left the text")
                press(.right, [.command], in: harness)
                waitForCaret("1:7", in: webView)
                workspace.addColumn()
                harness.shell.relayout(animated: false)
                press(.left, [.command, .control], in: harness)
                XCTAssertEqual(workspace.focusedIndex, editorIndex)
                waitForMonacoText(in: webView)
                press(.right, [.command], in: harness)
                harness.waitUntil("the column added on the right", timeout: 5) { workspace.focusedIndex == editorIndex + 1 }
                press(.left, [.command, .control], in: harness)
                waitForMonacoText(in: webView)
                edgeKeys.removeAll()
                moveCaretToTheDocumentStart(in: harness)
                waitForCaret("1:1", in: webView)

                // At column 1, then at the end of "# Flow", then back.
                press(.left, [.command, .shift], in: harness)
                press(.left, [.command], in: harness, isARepeat: true)
                press(.right, [.command], in: harness)
                press(.left, [.command], in: harness)
                press(.right, [.command, .shift], in: harness)
                waitForSelection("# Flow", in: editor, harness: harness)
                XCTAssertEqual(workspace.focusedIndex, editorIndex, "Shift, a held key or a caret before the edge left")
                // The selection ends at the line end.
                press(.right, [.command], in: harness)
                press(.down, [.command, .shift], in: harness)
                waitForSelection("\n\nEdited.\n", in: editor, harness: harness)
                XCTAssertEqual(workspace.focusedIndex, editorIndex, "a selection left")

                // No workspace above (one below): the page moves the caret
                // itself, as the key arrives, without asking the app.
                press(.up, [.command], in: harness)
                press(.right, [.command], in: harness)
                waitForCaret("1:7", in: webView)
                press(.up, [.command], in: harness)
                waitForCaret("1:1", in: webView)
                XCTAssertEqual(workspace.focusedIndex, editorIndex)
                XCTAssertEqual(edgeKeys, [], "the page asked the app about a key with nowhere to go")
                // Told before the workspace above went, the page asks the
                // app anyway: the caret moves.
                press(.right, [.command], in: harness)
                waitForCaret("1:7", in: webView)
                UIFlowHarness.run("window.webkit.messageHandlers.nirux.postMessage({ type: 'textEdgeKey', edge: 'up' }); 0", in: webView)
                waitForCaret("1:1", in: webView)

                press(.left, [.command], in: harness)
                harness.waitUntil("the column on the left", timeout: 5) { workspace.focusedIndex == editorIndex - 1 }
                UIFlowHarness.run("window.webkit.messageHandlers.nirux.postMessage({ type: 'textEdgeKey', edge: 'right' }); 0", in: webView)
                XCTAssertEqual(workspace.focusedIndex, editorIndex - 1, "a late edge key moved the keyboard")
                // Held down, Cmd+Arrow moves once: its repeats go nowhere.
                press(.right, [.command], in: harness, isARepeat: true)
                XCTAssertEqual(workspace.focusedIndex, editorIndex - 1, "a held Cmd+Right moved on")

                press(.right, [.command], in: harness)
                XCTAssertEqual(workspace.focusedIndex, editorIndex)
                waitForMonacoText(in: webView)
                press(.right, [.command], in: harness)
                press(.right, [.command], in: harness)
                harness.waitUntil("the column on the right", timeout: 5) { workspace.focusedIndex == editorIndex + 1 }

                // An agent's open brings the front editor up; the focus and
                // the keyboard stay where they were.
                let terminal = harness.window.firstResponder
                harness.shell.openEditorFromURL(try agentOpen(harness.repo + "/README.md", in: workspace))
                XCTAssertTrue(workspace.isFrontShown)
                XCTAssertEqual(workspace.focusedIndex, editorIndex + 1)
                UIFlowHarness.run("window.webkit.messageHandlers.nirux.postMessage({ type: 'textEdgeKey', edge: 'left' }); 0", in: webView)
                XCTAssertEqual(workspace.focusedIndex, editorIndex + 1, "an edge key navigated without the editor's keyboard")
                XCTAssertIdentical(harness.window.firstResponder, terminal)
            }
        }
    }

    /// Opened at an indented line, as a terminal's file link does, the caret
    /// is at column 1: Cmd+Left goes to the indent, then back to column 1,
    /// and only then leaves the editor.
    func testCommandLeftOnAnIndentedLineGoesToTheIndentFirst() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                let path = harness.repo + "/indented.txt"
                try "first\n    code();\n".write(toFile: path, atomically: true, encoding: .utf8)
                let (editorIndex, webView) = try openWithKeyboard(path, line: 2, in: harness)
                waitForCaret("2:1", in: webView)

                press(.left, [.command], in: harness)
                waitForCaret("2:5", in: webView)
                press(.left, [.command], in: harness)
                waitForCaret("2:1", in: webView)
                XCTAssertEqual(workspace.focusedIndex, editorIndex)
                press(.left, [.command], in: harness)
                harness.waitUntil("the column on the left", timeout: 5) { workspace.focusedIndex == editorIndex - 1 }
            }
        }
    }

    /// A Cmd+Left that put the caret on column 1 of an indented line counts
    /// in its own tab only: switching tabs moves no caret.
    func testCommandLeftInAnotherTabGoesToTheIndentFirst() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                let first = harness.repo + "/first.txt"
                let second = harness.repo + "/second.txt"
                try "    first();\n".write(toFile: first, atomically: true, encoding: .utf8)
                try "    second();\n".write(toFile: second, atomically: true, encoding: .utf8)
                let (editorIndex, webView) = try openWithKeyboard(first, line: 1, in: harness)
                let editor = try XCTUnwrap(workspace.columns[safe: editorIndex]?.editorColumn)
                waitForCaret("1:1", in: webView)

                press(.left, [.command], in: harness)
                waitForCaret("1:5", in: webView)
                press(.left, [.command], in: harness)
                waitForCaret("1:1", in: webView)

                harness.shell.openInEditorColumn(path: second)
                XCTAssertEqual(editor.activePath, second)
                waitForMonacoText(in: webView)
                press(.left, [.command], in: harness)
                waitForCaret("1:5", in: webView)
                press(.left, [.command], in: harness)
                waitForCaret("1:1", in: webView)
                XCTAssertEqual(workspace.focusedIndex, editorIndex)
                press(.left, [.command], in: harness)
                harness.waitUntil("the column on the left", timeout: 5) { workspace.focusedIndex == editorIndex - 1 }
            }
        }
    }

    /// In the first column, Cmd+Left at column 1 has nowhere to go and moves
    /// nothing: once the line is indented (an agent rewrote the file) and a
    /// column is on the left, Cmd+Left goes to the indent first.
    func testCommandLeftThatMovedNothingDoesntCountForTheIndent() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                let path = harness.repo + "/plain.txt"
                try "plain();\n".write(toFile: path, atomically: true, encoding: .utf8)
                let (editorIndex, webView) = try openWithKeyboard(path, line: 1, in: harness)
                harness.shell.moveColumn(.left)
                XCTAssertEqual(workspace.focusedIndex, editorIndex - 1)
                XCTAssertNil(harness.shell.adjacentColumnIndex(.left), "a column on the left")
                harness.window.makeFirstResponder(webView)
                waitForMonacoText(in: webView)
                waitForCaret("1:1", in: webView)

                press(.left, [.command], in: harness)
                UIFlowHarness.run("\(Self.focusedMonaco).getModel().setValue('    plain();\\n'); 0", in: webView)
                harness.shell.moveColumn(.right)
                XCTAssertEqual(workspace.focusedIndex, editorIndex)
                harness.window.makeFirstResponder(webView)
                waitForMonacoText(in: webView)
                waitForCaret("1:1", in: webView)
                press(.left, [.command], in: harness)
                waitForCaret("1:5", in: webView)
                XCTAssertEqual(workspace.focusedIndex, editorIndex, "Cmd+Left left before the indent")
            }
        }
    }

    /// Held down, Cmd+Arrow moves once from a Board column too, which has no
    /// terminal to take the key.
    func testHeldCommandArrowMovesOnceFromABoardColumn() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let shell = harness.shell
                let workspace = try XCTUnwrap(shell.activeWorkspace)
                shell.projectBoardClient = ProjectBoardFlowTests.FakeGitHub(openPullRequests: "[]", runs: "[]")
                shell.openProjectBoard()
                let boardIndex = workspace.focusedIndex
                XCTAssertNotNil(workspace.columns[safe: boardIndex]?.projectBoard)
                XCTAssertGreaterThan(boardIndex, 0)

                press(.left, [.command], in: harness, isARepeat: true)
                XCTAssertEqual(workspace.focusedIndex, boardIndex, "a held Cmd+Left moved on")
                press(.left, [.command], in: harness)
                XCTAssertEqual(workspace.focusedIndex, boardIndex - 1)
            }
        }
    }

    /// Cmd+Up on the first line and Cmd+Down on the last switch workspace;
    /// elsewhere they move the caret to the top or bottom of the file, and
    /// in Monaco's suggestion list, through the list.
    func testCommandUpAndDownSwitchWorkspaceFromTheFirstAndLastLine() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let shell = harness.shell
                let top = try XCTUnwrap(shell.activeWorkspace)
                shell.addWorkspace(title: "middle", cwd: harness.repo)
                let middle = try XCTUnwrap(shell.activeWorkspace)
                let (_, webView) = try openEditorWithKeyboard(in: harness)
                shell.addWorkspace(title: "bottom", cwd: harness.repo)
                let bottom = try XCTUnwrap(shell.activeWorkspace)
                shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === middle }))
                waitForMonacoText(in: webView)
                moveCaretToTheDocumentStart(in: harness)
                waitForCaret("1:1", in: webView)

                press(.down, [.command], in: harness)
                waitForCaret("4:1", in: webView)
                XCTAssertIdentical(shell.activeWorkspace, middle, "Cmd+Down before the last line switched")
                UIFlowHarness.run(Self.showTwoSuggestions, in: webView)
                waitForSuggestions(focusedRow: 0, in: webView)
                press(.down, [.command], in: harness)
                waitForSuggestions(focusedRow: 1, in: webView)
                XCTAssertIdentical(shell.activeWorkspace, middle, "Cmd+Down in the suggestion list switched")
                UIFlowHarness.run("\(Self.focusedMonaco).trigger('test', 'hideSuggestWidget', {}); 0", in: webView)
                press(.down, [.command], in: harness)
                harness.waitUntil("the workspace below", timeout: 5) { shell.activeWorkspace === bottom }

                shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === middle }))
                waitForMonacoText(in: webView)
                waitForCaret("4:1", in: webView)
                press(.up, [.command], in: harness)
                waitForCaret("1:1", in: webView)
                XCTAssertIdentical(shell.activeWorkspace, middle, "Cmd+Up after the first line switched")
                press(.up, [.command], in: harness)
                harness.waitUntil("the workspace above", timeout: 5) { shell.activeWorkspace === top }
            }
        }
    }

    /// The diff hides Monaco: Cmd+Arrow navigates again.
    func testCommandArrowsNavigateFromTheEditorDiff() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                let (editor, webView) = try openEditorWithKeyboard(in: harness)
                let editorIndex = workspace.focusedIndex
                harness.shell.toggleEditorDiff()
                harness.waitUntil("the diff of README.md") { editor.diffActivePath == harness.repo + "/README.md" }
                harness.waitUntil("the diff to hide Monaco's text", timeout: 10) { webView.inputContext == nil }

                press(.left, [.command], in: harness)
                XCTAssertEqual(workspace.focusedIndex, editorIndex - 1)
            }
        }
    }

    func testCommandArrowsEditTheAddressBar() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
                let page = URL(fileURLWithPath: harness.repo + "/README.md").absoluteString
                workspace.addColumn(webViewURL: page)
                let browserIndex = workspace.focusedIndex
                let browser = try XCTUnwrap(workspace.columns[safe: browserIndex]?.webViewColumn)
                browser.focusAddressBar()
                let fieldEditor = try XCTUnwrap(harness.window.firstResponder as? NSTextView)
                let length = (fieldEditor.string as NSString).length
                XCTAssertGreaterThan(length, 0)
                fieldEditor.setSelectedRange(NSRange(location: length, length: 0))

                press(.left, [.command], in: harness)
                XCTAssertEqual(workspace.focusedIndex, browserIndex)
                XCTAssertEqual(fieldEditor.selectedRange(), NSRange(location: 0, length: 0))
                press(.right, [.command, .shift], in: harness)
                XCTAssertEqual(fieldEditor.selectedRange(), NSRange(location: 0, length: length))
            }
        }
    }

    /// Outside text, Cmd+Arrow keeps navigating, even where WebKit would
    /// take it: on a page that scrolls, Cmd+Down switches workspace.
    func testCommandArrowsNavigateOutsideText() throws {
        try UIFlowHarness.run { harness in
            try harness.withApp {
                let shell = harness.shell
                let workspace = try XCTUnwrap(shell.activeWorkspace)
                let page = harness.repo + "/long.html"
                try String(repeating: "<p>Line</p>\n", count: 400).write(toFile: page, atomically: true, encoding: .utf8)
                workspace.addColumn(webViewURL: URL(fileURLWithPath: page).absoluteString)
                let webView = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.webViewColumn?.webView)
                harness.waitUntil("the page to load") { webView.url != nil && !webView.isLoading }
                shell.addWorkspace(title: "below", cwd: harness.repo)
                let below = try XCTUnwrap(shell.activeWorkspace)
                shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace }))
                harness.window.makeFirstResponder(webView)
                XCTAssertIdentical(shell.activeWorkspace, workspace)
                XCTAssertNil(webView.inputContext, "the page has text with the keyboard")

                press(.down, [.command], in: harness)
                harness.waitUntil("the workspace below", timeout: 5) { shell.activeWorkspace === below }
            }
        }
    }

    /// An agent's open never takes the keyboard from where the user may be
    /// typing: not even once an earlier open focused the editor column, nor
    /// when a panel closes afterwards, in the workspace in front or in
    /// another one.
    func testAgentOpensLeaveTheKeyboardWhereItWas() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            @MainActor func open(_ file: String) throws {
                shell.openEditorFromURL(try agentOpen(harness.repo + "/" + file, in: workspace))
                XCTAssertIdentical(shell.activeWorkspace, workspace)
                XCTAssertTrue(workspace.isFrontShown)
                XCTAssertEqual(workspace.front?.editorColumn?.activePath, harness.repo + "/" + file)
            }
            let terminal = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.terminalView)
            harness.window.makeFirstResponder(terminal)
            try open("README.md")
            try open(UIFlowHarness.searchTarget)
            XCTAssertIdentical(harness.window.firstResponder, terminal)
            shell.showCommandPalette()
            shell.commandPalette?.dismiss()
            XCTAssertIdentical(harness.window.firstResponder, terminal, "closing the palette took the keyboard")

            shell.addWorkspace(title: "other", cwd: harness.repo)
            let other = try XCTUnwrap(shell.activeWorkspace?.columns.first?.terminalView)
            XCTAssertIdentical(harness.window.firstResponder, other)
            // A task not on screen keeps the view and the keyboard.
            shell.openEditorFromURL(try agentOpen(harness.repo + "/README.md", in: workspace))
            XCTAssertNotIdentical(shell.activeWorkspace, workspace)
            XCTAssertIdentical(harness.window.firstResponder, other)
        }
    }

    /// A search result or a terminal's file link opens the editor with the
    /// keyboard, whether it adds the column or reuses it, and so does the
    /// palette's Open Editor.
    func testUserOpensGiveTheEditorTheKeyboard() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let terminal = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.terminalView)
            let opens: [(String, () -> Void)] = [
                ("README.md", { shell.openInEditorColumn(path: harness.repo + "/README.md") }),
                (UIFlowHarness.searchTarget, { shell.openInEditorColumn(path: harness.repo + "/" + UIFlowHarness.searchTarget) }),
                ("a new editor", { shell.openEditorColumn() })
            ]
            for (name, open) in opens {
                harness.window.makeFirstResponder(terminal)
                open()
                let editor = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.editorColumn)
                XCTAssertIdentical(
                    harness.window.firstResponder, UIFlowHarness.descendant(of: editor, as: WKWebView.self),
                    "opening \(name) left the keyboard behind"
                )
            }
        }
    }

    /// The user's moves to the front editor an agent brought up give it the
    /// keyboard: Cmd+1…9, the sidebar, a workspace switch. ⌘Y sends it back
    /// to the terminal it came from and brings it up again as it was.
    func testUserMovesGiveTheFrontEditorTheKeyboard() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let terminalIndex = workspace.focusedIndex
            let terminal = try XCTUnwrap(workspace.columns[safe: terminalIndex]?.terminalView)
            harness.window.makeFirstResponder(terminal)
            shell.openEditorFromURL(try agentOpen(harness.repo + "/README.md", in: workspace))
            let frontIndex = try XCTUnwrap(workspace.frontIndex)
            let editor = try XCTUnwrap(workspace.front?.editorColumn)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))
            XCTAssertIdentical(harness.window.firstResponder, terminal)

            shell.focusColumn(number: frontIndex + 1)
            XCTAssertIdentical(harness.window.firstResponder, webView, "Cmd+\(frontIndex + 1)")
            harness.window.makeFirstResponder(terminal)
            shell.sidebar.onColumnClicked?(shell.activeWSIndex, frontIndex)
            XCTAssertIdentical(harness.window.firstResponder, webView, "the sidebar")

            shell.addWorkspace(title: "other", cwd: harness.repo)
            shell.switchToWorkspace(try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace }))
            XCTAssertIdentical(harness.window.firstResponder, webView, "the workspace switch")

            shell.toggleFront()
            XCTAssertFalse(workspace.isFrontShown)
            XCTAssertEqual(workspace.focusedIndex, terminalIndex)
            XCTAssertIdentical(harness.window.firstResponder, terminal, "⌘Y down")
            shell.toggleFront()
            XCTAssertTrue(workspace.isFrontShown)
            XCTAssertIdentical(workspace.front?.editorColumn, editor)
            XCTAssertEqual(editor.activePath, harness.repo + "/README.md")
            XCTAssertIdentical(harness.window.firstResponder, webView, "⌘Y up")
        }
    }

    // MARK: - Front editor

    /// Brought up by an agent, the front editor stands centred over the row,
    /// which stays where it was; Esc that nothing in it takes sends it back,
    /// the terminal it came from taking the focus and the keyboard.
    func testFrontEditorLeavesTheRowWhereItWas() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let terminalIndex = workspace.focusedIndex
            let terminal = try XCTUnwrap(workspace.columns[safe: terminalIndex]?.terminalView)
            harness.window.makeFirstResponder(terminal)
            let row = workspace.columnFrames
            shell.openEditorFromURL(try agentOpen(harness.repo + "/" + UIFlowHarness.searchTarget, in: workspace))
            let front = try XCTUnwrap(workspace.front)
            XCTAssertTrue(workspace.isFrontShown)
            XCTAssertFalse(front.view.isHidden)
            XCTAssertEqual(workspace.columnFrames, row, "the row moved")
            XCTAssertEqual(front.view.frame.midX, workspace.frontHost.bounds.midX, accuracy: 1)

            shell.focusColumnByIndex(try XCTUnwrap(workspace.frontIndex))
            XCTAssertIdentical(harness.window.firstResponder, UIFlowHarness.descendant(of: front.view, as: WKWebView.self))
            let webView = try UIFlowHarness.loadedPage(of: try XCTUnwrap(front.editorColumn))
            waitForMonacoText(in: webView)
            UIFlowHarness.run(
                "document.activeElement.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true })); 0", in: webView
            )
            harness.waitUntil("the front editor to go back") { !workspace.isFrontShown }
            XCTAssertEqual(workspace.focusedIndex, terminalIndex)
            XCTAssertIdentical(harness.window.firstResponder, terminal)
            XCTAssertEqual(workspace.columnFrames, row)
        }
    }

    /// An agent's open while the user types waits behind a pill instead of
    /// coming up over them; the pill brings it up with the keyboard.
    func testAgentOpenWhileTypingWaitsBehindAPill() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let terminal = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.terminalView)
            harness.window.makeFirstResponder(terminal)
            shell.lastTypedAt = ProcessInfo.processInfo.systemUptime
            shell.openEditorFromURL(try agentOpen(harness.repo + "/README.md", in: workspace))
            XCTAssertFalse(workspace.isFrontShown)
            XCTAssertEqual(workspace.front?.editorColumn?.activePath, harness.repo + "/README.md")
            XCTAssertIdentical(harness.window.firstResponder, terminal)

            workspace.frontHost.onPillClick()
            XCTAssertTrue(workspace.isFrontShown)
            let front = try XCTUnwrap(workspace.front)
            XCTAssertIdentical(harness.window.firstResponder, UIFlowHarness.descendant(of: front.view, as: WKWebView.self))
        }
    }

    /// A double-click on its header puts the front editor in the row after
    /// the terminal it came from, with the keyboard; another brings it back
    /// up as the front editor, the same editor on the same file.
    func testFrontEditorGoesIntoTheRowAndBack() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let terminalIndex = workspace.focusedIndex
            let rowCount = workspace.rowCount
            shell.openInEditorColumn(path: harness.repo + "/README.md")
            let column = try XCTUnwrap(workspace.front)
            let editor = try XCTUnwrap(column.editorColumn)
            let header = try XCTUnwrap(column.header)
            let webView = try XCTUnwrap(UIFlowHarness.descendant(of: editor, as: WKWebView.self))

            XCTAssertTrue(shell.headerDoubleClicked(header))
            XCTAssertNil(workspace.front)
            XCTAssertEqual(workspace.rowCount, rowCount + 1)
            XCTAssertIdentical(workspace.columns[safe: terminalIndex + 1], column)
            XCTAssertEqual(workspace.focusedIndex, terminalIndex + 1)
            XCTAssertEqual(column.widthFraction, ColumnWidth.half.fraction, "born in front")
            XCTAssertIdentical(harness.window.firstResponder, webView, "in the row")
            column.widthFraction = ColumnWidth.third.fraction

            XCTAssertTrue(shell.headerDoubleClicked(header))
            XCTAssertIdentical(workspace.front, column)
            XCTAssertTrue(workspace.isFrontShown)
            XCTAssertEqual(workspace.rowCount, rowCount)
            XCTAssertEqual(editor.activePath, harness.repo + "/README.md")
            XCTAssertIdentical(harness.window.firstResponder, webView, "back up")

            XCTAssertTrue(shell.headerDoubleClicked(header))
            XCTAssertEqual(column.widthFraction, ColumnWidth.third.fraction, "its width in the row")
        }
    }

    /// A header's double-click is two presses on it within the interval: a
    /// second press whose first went elsewhere (the pill, the shade), or
    /// came too long before, leaves the column there.
    func testHeaderDoubleClickNeedsBothPressesOnIt() throws {
        try UIFlowHarness.run { harness in
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            harness.shell.openInEditorColumn(path: harness.repo + "/README.md")
            let column = try XCTUnwrap(workspace.front)
            let header = try XCTUnwrap(column.header)
            let interval = NSEvent.doubleClickInterval
            let start = ProcessInfo.processInfo.systemUptime
            let press = { (clickCount: Int, at: TimeInterval) in
                header.mouseDown(with: try self.mousePress(on: header, clickCount: clickCount, at: start + at, in: harness))
            }

            try press(2, 0)
            XCTAssertIdentical(workspace.front, column, "its first press went elsewhere")

            try press(1, 10)
            try press(2, 10 + interval + 0.05)
            XCTAssertIdentical(workspace.front, column, "just past the interval")

            try press(1, 20)
            try press(2, 20 + interval / 2)
            XCTAssertNil(workspace.front, "both on it: in the row")
        }
    }

    /// Bring to Centre is off on the row's only open column with no front
    /// editor: the row keeps a column.
    func testBringToCentreIsOffOnTheRowsLastColumn() throws {
        try UIFlowHarness.run { harness in
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            let (index, _) = try addRowEditor(harness.repo + "/README.md", in: harness)
            let editorColumn = try XCTUnwrap(workspace.columns[safe: index])
            let header = try XCTUnwrap(editorColumn.header)
            let bringToCentre = { header.currentMenu().items.first { $0.title == "Bring to Centre" } }
            XCTAssertNotNil(try XCTUnwrap(bringToCentre()).action, "a terminal stays in the row")

            let others = workspace.columns.filter { $0 !== editorColumn }
            others.forEach { $0.isClosing = true }
            defer { others.forEach { $0.isClosing = false } }
            XCTAssertNil(try XCTUnwrap(bringToCentre()).action)
        }
    }

    /// Bring to Centre on a row editor while a front one waits: the two
    /// swap, the front one taking the row editor's place and width.
    func testRowEditorComesUpInTheFrontOnesPlace() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            shell.openInEditorColumn(path: harness.repo + "/README.md")
            let oldFront = try XCTUnwrap(workspace.front)
            shell.toggleFront()
            XCTAssertFalse(workspace.isFrontShown)
            let (index, editor) = try addRowEditor(harness.repo + "/README.md", in: harness)
            let row = try XCTUnwrap(workspace.columns[safe: index])
            let width = row.widthFraction
            let rowCount = workspace.rowCount

            XCTAssertTrue(shell.headerDoubleClicked(try XCTUnwrap(row.header)))
            XCTAssertIdentical(workspace.front, row)
            XCTAssertTrue(workspace.isFrontShown)
            XCTAssertIdentical(workspace.columns[safe: index], oldFront)
            XCTAssertEqual(oldFront.widthFraction, width)
            XCTAssertEqual(workspace.rowCount, rowCount)
            XCTAssertIdentical(harness.window.firstResponder, UIFlowHarness.descendant(of: editor, as: WKWebView.self))
        }
    }

    /// An agent's open for a task not on screen keeps the view and the
    /// keyboard: the pill waits on the task's sidebar row, whose click
    /// brings the front editor up with the keyboard.
    func testAgentOpenForATaskOutOfViewWaitsOnItsRow() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            shell.addWorkspace(title: "other", cwd: harness.repo)
            let other = try XCTUnwrap(shell.activeWorkspace)
            let terminal = try XCTUnwrap(other.columns.first?.terminalView)
            harness.window.makeFirstResponder(terminal)

            shell.openEditorFromURL(try agentOpen(harness.repo + "/README.md", in: workspace))
            XCTAssertIdentical(shell.activeWorkspace, other)
            XCTAssertIdentical(harness.window.firstResponder, terminal)
            XCTAssertFalse(workspace.isFrontShown)
            XCTAssertEqual(workspace.frontPill, "README.md")

            shell.sidebar.onWorkspaceClicked?(try XCTUnwrap(shell.workspaces.firstIndex { $0 === workspace }))
            XCTAssertIdentical(shell.activeWorkspace, workspace)
            XCTAssertTrue(workspace.isFrontShown)
            XCTAssertNil(workspace.frontPill)
            let front = try XCTUnwrap(workspace.front)
            XCTAssertIdentical(harness.window.firstResponder, UIFlowHarness.descendant(of: front.view, as: WKWebView.self))
        }
    }

    /// A click on the shaded row sends the front editor back and gives the
    /// clicked column the focus and the keyboard.
    func testClickOnTheRowSendsTheFrontEditorBack() throws {
        try UIFlowHarness.run { harness in
            let shell = harness.shell
            let workspace = try XCTUnwrap(shell.activeWorkspace)
            let terminalIndex = workspace.focusedIndex
            let column = try XCTUnwrap(workspace.columns[safe: terminalIndex])
            shell.openInEditorColumn(path: harness.repo + "/README.md")
            XCTAssertTrue(workspace.isFrontShown)
            XCTAssertEqual(workspace.focusedIndex, workspace.frontIndex)
            let frame = column.view.frame
            let point = workspace.frontHost.convert(NSPoint(x: frame.midX, y: frame.midY), from: column.view.superview)
            workspace.frontHost.onShadeClick(point)
            XCTAssertFalse(workspace.isFrontShown)
            XCTAssertEqual(workspace.focusedIndex, terminalIndex)
            XCTAssertIdentical(harness.window.firstResponder, column.terminalView)
        }
    }

    /// An agent's open in the workspace in front leaves the address bar
    /// being typed in alone.
    func testAgentOpensLeaveTheAddressBarTheKeyboard() throws {
        try UIFlowHarness.run { harness in
            let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
            workspace.addColumn(webViewURL: URL(fileURLWithPath: harness.repo + "/README.md").absoluteString)
            let browser = try XCTUnwrap(workspace.columns[safe: workspace.focusedIndex]?.webViewColumn)
            browser.focusAddressBar()
            let fieldEditor = try XCTUnwrap(harness.window.firstResponder as? NSTextView)

            harness.shell.openEditorFromURL(try agentOpen(harness.repo + "/README.md", in: workspace))
            XCTAssertTrue(workspace.isFrontShown)
            XCTAssertIdentical(harness.window.firstResponder, fieldEditor)
            XCTAssertTrue((fieldEditor.delegate as? NSView)?.isDescendant(of: browser) == true, "another field has the keyboard")
        }
    }

    // MARK: - Helpers

    /// What `nirux://open-editor` asks for when an agent opens `path`.
    private func agentOpen(_ path: String, in workspace: WorkspaceState) throws -> OpenEditorRequest {
        try XCTUnwrap(OpenEditorRequest(
            queryItems: [URLQueryItem(name: "file", value: path), URLQueryItem(name: "workspace", value: workspace.id)],
            canonicalize: { $0 },
            isOpenableFile: { _ in true }
        ))
    }

    /// A left press on the middle of `view`, the `clickCount`th in a row, at
    /// `timestamp`.
    private func mousePress(
        on view: NSView, clickCount: Int, at timestamp: TimeInterval, in harness: UIFlowHarness
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil),
            modifierFlags: [], timestamp: timestamp, windowNumber: harness.window.windowNumber,
            context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1
        ))
    }

    /// Adds an editor column to the row on `path` at `line`, as a restored
    /// one is, with the keyboard.
    private func addRowEditor(_ path: String, line: Int? = nil, in harness: UIFlowHarness) throws -> (Int, EditorColumn) {
        let workspace = try XCTUnwrap(harness.shell.activeWorkspace)
        workspace.addEditorColumn(workspaceCwd: harness.repo)
        let editorIndex = workspace.focusedIndex
        let editor = try XCTUnwrap(workspace.columns[safe: editorIndex]?.editorColumn)
        harness.shell.wireEditor(editor)
        editor.open(path: path, line: line)
        harness.shell.relayout(animated: false)
        harness.shell.focusActiveTerminal(in: harness.window, editorTakesKeyboard: true)
        return (editorIndex, editor)
    }

    /// Opens `path` at `line` in an editor column of the row, the caret as
    /// a terminal's file link leaves it: Monaco has the keyboard.
    private func openWithKeyboard(_ path: String, line: Int, in harness: UIFlowHarness) throws -> (Int, WKWebView) {
        let (editorIndex, editor) = try addRowEditor(path, line: line, in: harness)
        XCTAssertIdentical(harness.window.firstResponder, UIFlowHarness.descendant(of: editor, as: WKWebView.self))
        let webView = try UIFlowHarness.loadedPage(of: editor)
        waitForMonacoText(in: webView)
        return (editorIndex, webView)
    }

    /// Opens README.md in an editor column of the row, its Monaco with the keyboard.
    private func openEditorWithKeyboard(in harness: UIFlowHarness) throws -> (EditorColumn, WKWebView) {
        let (_, editor) = try addRowEditor(harness.repo + "/README.md", in: harness)
        harness.waitUntil("the editor to open README.md") { editor.activePath == harness.repo + "/README.md" }
        // A click in Monaco gives it the keyboard.
        let webView = try UIFlowHarness.loadedPage(of: editor)
        harness.window.makeFirstResponder(webView)
        harness.waitUntil("Monaco to take text") { webView.inputContext != nil }
        return (editor, webView)
    }

    private func press(_ arrow: Arrow, _ modifiers: NSEvent.ModifierFlags, in harness: UIFlowHarness, isARepeat: Bool = false) {
        // Arrow keys always carry these flags.
        harness.press(
            String(Character(UnicodeScalar(arrow.character)!)), keyCode: arrow.rawValue,
            modifiers.union([.function, .numericPad]), isARepeat: isARepeat
        )
    }

    /// The Monaco editor whose text has the keyboard, in the page's script.
    private static let focusedMonaco = "monaco.editor.getEditors().filter(function (e) { return e.hasTextFocus(); })[0]"

    /// Opens Monaco's suggestion list with two suggestions. The page has no
    /// worker, so its word suggestions never come: a provider for the file's
    /// language answers first.
    private static let showTwoSuggestions = """
        (function () {
            var editor = \(focusedMonaco);
            monaco.languages.registerCompletionItemProvider(editor.getModel().getLanguageId(), {
                provideCompletionItems: function (model, position) {
                    var range = new monaco.Range(position.lineNumber, position.column, position.lineNumber, position.column);
                    return { suggestions: ["alpha", "beta"].map(function (word) {
                        return { label: word, kind: monaco.languages.CompletionItemKind.Text, insertText: word, range: range };
                    }) };
                }
            });
            editor.trigger("test", "editor.action.triggerSuggest", {});
            return 0;
        })()
        """

    /// Waits until Monaco's text has the keyboard, as the page and the app
    /// both see it. After the keyboard comes back, the web view's input
    /// context can still be the one from before: either a key would reach
    /// the page ahead of the focus, or the app would send it to the menu.
    private func waitForMonacoText(in webView: WKWebView, file: StaticString = #filePath, line: UInt = #line) {
        let script = "(\(Self.focusedMonaco)) ? 'focused' : ''"
        UIFlowHarness.waitForAnswer("Monaco to take text", to: script, in: webView, file: file, line: line) {
            $0 == "focused" && webView.inputContext != nil
        }
    }

    /// Asks the page for Monaco's caret ("line:column") until it is
    /// `expected`: the page handles keys one at a time, after they were sent.
    private func waitForCaret(_ expected: String, in webView: WKWebView, file: StaticString = #filePath, line: UInt = #line) {
        let script = "(function () { var e = \(Self.focusedMonaco); if (!e) return ''; "
            + "var p = e.getPosition(); return p.lineNumber + ':' + p.column; })()"
        UIFlowHarness.waitForAnswer("Monaco's caret at \(expected)", to: script, in: webView, file: file, line: line) {
            $0 == expected
        }
    }

    /// Waits until Monaco's suggestion list shows two suggestions or more,
    /// row `focusedRow` focused.
    private func waitForSuggestions(
        focusedRow: Int, in webView: WKWebView, file: StaticString = #filePath, line: UInt = #line
    ) {
        let script = "(function () { var list = document.querySelector('.suggest-widget.visible'); if (!list) return ''; "
            + "var focused = list.querySelector('.monaco-list-row.focused'); "
            + "return list.querySelectorAll('.monaco-list-row').length + ':' + (focused ? focused.getAttribute('data-index') : ''); })()"
        UIFlowHarness.waitForAnswer("suggestions with row \(focusedRow) focused", to: script, in: webView, file: file, line: line) {
            let parts = $0.split(separator: ":", omittingEmptySubsequences: false)
            return parts.count == 2 && (Int(parts[0]) ?? 0) >= 2 && parts[1] == "\(focusedRow)"
        }
    }

    /// Puts Monaco's caret at the start of README.md wherever it was, without
    /// a key that could leave the editor: Shift+Cmd+Down selects to the end
    /// (or nothing, from there), then Cmd+Up collapses the selection or
    /// moves up from the last line.
    private func moveCaretToTheDocumentStart(in harness: UIFlowHarness) {
        press(.down, [.command, .shift], in: harness)
        press(.up, [.command], in: harness)
    }

    /// Asks Monaco for its selection until it is `expected`: the page
    /// handles keys one at a time, after they were sent.
    private func waitForSelection(
        _ expected: String, in editor: EditorColumn, harness: UIFlowHarness,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        var latest: String?
        var asking = false
        harness.waitUntil("Monaco to select \(expected.debugDescription)", timeout: 10, file: file, line: line) {
            if !asking {
                asking = true
                editor.requestSelection { selection in
                    latest = selection?.text
                    asking = false
                }
            }
            return latest == expected
        }
    }
}
