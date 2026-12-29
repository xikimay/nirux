import AppKit
import WebKit

// MARK: - Key Interception & Click-to-Focus

extension NiruxApp {
    /// Click on a column to focus it without changing layout.
    func setupClickToFocus() {
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let shell = self?.shell else { return event }
            // Before the click is handled, so a toast it shows stays.
            if event.window === self?.mainWindow {
                shell.dismissToastOnInput()
                shell.dismissBannerOnClick(event)
            }
            shell.clickBegan(onColumn: Self.column(under: event, in: shell.activeWorkspaceForKeyIntercept))
            return event // pass through so ghostty still handles selection etc.
        }
    }

    static func terminalWithKeyboard(in workspace: WorkspaceState, window: NSWindow?) -> ColumnState? {
        guard let responder = window?.firstResponder else { return nil }
        return workspace.columns.first { !$0.isClosing && $0.terminalView === responder }
    }

    /// The index of the column of `workspace` the click `event` landed on.
    private static func column(under event: NSEvent, in workspace: WorkspaceState?) -> Int? {
        guard let workspace, let contentView = event.window?.contentView,
              let hitView = contentView.hitTest(contentView.convert(event.locationInWindow, from: nil))
        else { return nil }
        return workspace.columns.firstIndex { hitView === $0.view || hitView.isDescendant(of: $0.view) }
    }

    /// Also consume flagsChanged to prevent ghostty from sending modifier
    /// key events to the PTY (breaks Claude Code's kitty keyboard protocol)
    private func setupModifierInterceptor() -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
            guard let shell = self?.shell, event.window === self?.mainWindow else { return event }
            if shell.isOverlayActive { return event }
            guard let workspace = shell.activeWorkspaceForKeyIntercept,
                  let col = workspace.columns[safe: workspace.focusedIndex]
            else { return event }
            // Don't consume modifiers for web content columns, or while a
            // find field is typing.
            if Self.takesWebContentKeys(col) || workspace.findFieldColumn != nil || workspace.isThreadFocused { return event }
            return nil
        }
    }

    /// A key typed while a find field has the focus edits the field, never
    /// a PTY or page (see TerminalFindKeyRouting).
    private static func routeFindFieldKey(_ event: NSEvent, in column: ColumnState) -> NSEvent? {
        switch TerminalFindKeyRouting.routeInField(keyCode: event.keyCode, modifierFlags: event.modifierFlags) {
        case .field:
            return event
        case .menuThenField:
            return Self.performMenuKeyEquivalent(event) ? nil : event
        case .fieldEditor:
            column.findBar?.field.currentEditor()?.keyDown(with: event)
            return nil
        }
    }

    /// Escape with the terminal's find bar open closes the bar instead of
    /// reaching the PTY (see TerminalFindKeyRouting). True when consumed.
    private static func closeFindBarOnEscape(_ event: NSEvent, in column: ColumnState) -> Bool {
        guard column.isFindBarOpen,
              TerminalFindKeyRouting.closesOpenFindBar(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
        else { return false }
        column.closeFindBar()
        return true
    }

    /// A key that types into the terminal (bytes for the PTY, or ⌘V,
    /// which ghostty pastes and notes as input — see
    /// `PtySession.isUserText`) takes the agent-exit notice down at once.
    private static func dismissAgentExitIfTyping(_ event: NSEvent, in column: ColumnState) {
        let pastes = event.modifierFlags.contains(.command) && WebContentKeyRouting.typesLetter(
            "v", ansiKeyCode: 0x09,
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode
        )
        guard pastes || !KeyMapper.bytesForEvent(event).isEmpty else { return }
        column.dismissAgentExitOnTyping()
    }

    /// Cmd+Arrow and Shift+Cmd+Arrow go to the text that has the keyboard
    /// in a browser or editor column (Monaco, a field of the page, the
    /// address bar) rather than to the menu: see
    /// `WebContentKeyRouting.movesCaretToTextEdge`. True when consumed.
    private static func moveCaretInFocusedText(_ event: NSEvent, in column: ColumnState) -> Bool {
        guard WebContentKeyRouting.movesCaretToTextEdge(keyCode: event.keyCode, modifierFlags: event.modifierFlags),
              let responder = event.window?.firstResponder as? NSView,
              responder.isDescendant(of: column.view)
        else { return false }
        if let webView = responder as? WKWebView {
            // WKWebView has an input context only while the page's focused
            // element takes text. It then hands the key to the page, and
            // resends it if the page leaves it unhandled: that time it
            // answers false, and the menu gets the key. The editor's page
            // handles a Cmd+Arrow at the caret's edge itself, asking the
            // shell to navigate (EditorColumn.onTextEdgeKey), once told
            // where the key could go.
            guard webView.inputContext != nil else { return false }
            if !event.isARepeat, event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command] {
                column.editorColumn?.sendTextEdgeDestinations()
            }
            return webView.performKeyEquivalent(with: event)
        }
        if let fieldEditor = responder as? NSTextView, fieldEditor.isEditable {
            // Returned to AppKit, the key would reach the menu first.
            fieldEditor.keyDown(with: event)
            return true
        }
        return false
    }

    /// The menu's take on a key the interceptor hands it, held navigation
    /// consumed (`isHeldNavigation`). True when consumed.
    private static func performMenuKeyEquivalent(_ event: NSEvent) -> Bool {
        if isHeldNavigation(event) { return true }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
    }

    /// An auto-repeat of Cmd+Arrow or Control+Cmd+Arrow on its way to the
    /// menu (Focus Left/Right, Workspace Up/Down): a held key moves once,
    /// not on through every column or workspace.
    private static func isHeldNavigation(_ event: NSEvent) -> Bool {
        event.isARepeat
            && WebContentKeyRouting.navigatesColumnsOrWorkspaces(keyCode: event.keyCode, modifierFlags: event.modifierFlags)
    }

    /// A column whose keyboard is a web view's: browser, editor, Branch
    /// Review. Returned to AppKit, a Cmd-chord would go to its page before
    /// the menu (Cmd+Down would scroll instead of switching workspace).
    static func takesWebContentKeys(_ column: ColumnState) -> Bool {
        column.isWebView || column.isEditor || column.isBranchReview
    }

    /// WebView and Editor (Monaco) columns handle their own keyboard
    /// input, but Cmd+key combos must bypass the WebView so menu
    /// shortcuts (Cmd+T, Ctrl+Cmd+Arrow, etc.) keep working. A
    /// WKWebView with the keyboard hands every Cmd-chord to its page
    /// first, and Monaco keeps the arrows it binds, so we invoke the
    /// menu action directly and consume the event.
    private static func routeWebContentKey(_ event: NSEvent, in col: ColumnState) -> NSEvent? {
        if col.isFront, let editor = col.editorColumn {
            if NiruxShortcuts.editorBack.matches(event), editor.walkHistory(.back) { return nil }
            if NiruxShortcuts.editorForward.matches(event), editor.walkHistory(.forward) { return nil }
        }
        guard event.modifierFlags.contains(.command) else { return event }
        if moveCaretInFocusedText(event, in: col) { return nil }
        // Browser back/forward — handled here rather than as
        // menu items: menu items would also consume Cmd+[/] in
        // EDITOR columns, killing Monaco's indent/outdent-line
        // shortcuts with a no-op action.
        if col.isWebView,
           event.modifierFlags.intersection([.command, .option, .control, .shift]) == [.command] {
            let typed = [event.characters, event.charactersIgnoringModifiers]
            if typed.contains("[") {
                col.webViewColumn?.goBack()
                return nil
            }
            if typed.contains("]") {
                col.webViewColumn?.goForward()
                return nil
            }
        }
        if WebContentKeyRouting.passesToWebContent(
            isEditor: col.isEditor,
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags
        ) {
            return event
        }
        // Cmd+W: in an editor with open tabs, close the active
        // tab first (the front editor's item on screen); only fall
        // through to "Close Column" once the tab list is empty.
        // Mirrors VSCode/Cursor.
        if col.isEditor,
           WebContentKeyRouting.typesLetter(
               "w", ansiKeyCode: 0x0D,
               characters: event.characters,
               charactersIgnoringModifiers: event.charactersIgnoringModifiers,
               keyCode: event.keyCode
           ),
           let editor = col.editorColumn, editor.activePath != nil {
            editor.closeShown()
            return nil
        }
        // Let the menu bar handle this key equivalent directly,
        // bypassing the WebView's performKeyEquivalent
        if Self.performMenuKeyEquivalent(event) {
            return nil // consumed by menu
        }
        return event // no menu match — let WebView handle it
    }

    /// A key typed into a restored agent's column that hasn't resumed asks
    /// for it now, without the on-screen wait. The key itself has no shell
    /// to go to. True when consumed.
    static func resumeAwaitingAgentOnTyping(_ event: NSEvent, in column: ColumnState) -> Bool {
        guard column.isAwaitingResume else { return false }
        if !KeyMapper.bytesForEvent(event).isEmpty { column.onResumeDeferredAgent?() }
        return true
    }

    /// Route ALL key input directly to PTY, bypassing ghostty entirely.
    /// Ghostty only handles rendering — we handle ALL input.
    /// This prevents ghostty's broken inMemory key handling from interfering.
    /// Returns the event monitors, for a test to remove.
    @discardableResult
    func setupKeyInterceptor() -> [Any] {
        let modifierMonitor = setupModifierInterceptor()

        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            // Only the main window's columns are routed here. Other windows —
            // panels, a detached Web Inspector, Sparkle — keep AppKit's own
            // key handling instead of feeding the focused column.
            guard let self, event.window === self.mainWindow else { return event }
            return self.routeMainWindowKey(event)
        }
        return [modifierMonitor, keyMonitor].compactMap { $0 }
    }

    /// A key for the main window, routed to its focused column: nil once
    /// taken, the key back when AppKit should handle it. The canary sends
    /// its terminal keys here too (NiruxApp+Canary).
    func routeMainWindowKey(_ event: NSEvent) -> NSEvent? {
        guard let shell else { return event }
        if !event.modifierFlags.contains(.command) { shell.lastTypedAt = event.timestamp }
        // Before the key is handled, so a toast it shows stays.
        shell.dismissToastOnInput()
        shell.workspaceCardSawKey(event)

        // Don't intercept when an overlay is active (picker, etc.)
        if shell.isOverlayActive { return event }

        if event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let window = event.window, let responder = window.firstResponder as? NSView, responder.isDescendant(of: shell.sidebar) {
            if event.modifierFlags.contains(.shift) { window.selectPreviousKeyView(nil) }
            else { window.selectNextKeyView(nil) }
            return nil
        }
        if let toggle = event.window?.firstResponder as? SidebarSectionToggleView, toggle.takesKeyboard {
            guard event.pressesControl else { return event }
            if !event.isARepeat { toggle.keyDown(with: event) }
            return nil
        }
        if let button = event.window?.firstResponder as? NSButton,
           button === shell.sidebar.finishedCloseButton || button === shell.titleBarReadout?.capsule.button {
            guard event.pressesControl else { return event }
            if !event.isARepeat { button.performClick(nil) }
            return nil
        }

        guard let workspace = shell.activeWorkspaceForKeyIntercept else { return event }
        if workspace.isThreadFocused, let thread = workspace.thread {
            guard event.modifierFlags.contains(.command) else { return event }
            return thread.movesCaret(event) || Self.performMenuKeyEquivalent(event) ? nil : event
        }
        let terminal = Self.terminalWithKeyboard(in: workspace, window: event.window)
        guard let col = terminal ?? workspace.columns[safe: workspace.focusedIndex] else { return event }

        // Keys follow a find field while it has the focus,
        // even when the focused column changed without moving the
        // keyboard (a resize drag, an agent opening an editor column).
        if let findColumn = workspace.findFieldColumn {
            return Self.routeFindFieldKey(event, in: findColumn)
        }

        if Self.takesWebContentKeys(col) {
            return Self.routeWebContentKey(event, in: col)
        }

        if Self.closeFindBarOnEscape(event, in: col) { return nil }

        // A column without a PTY (a Board) hands its keys back to AppKit,
        // which sends Cmd-chords to the menu.
        guard let pty = col.pty else { return Self.isHeldNavigation(event) ? nil : event }
        // A task on Nirux Cloud: its terminal's cover takes the keys, menu
        // shortcuts aside. The shell under it would start a second copy.
        if col.cloudOverlay != nil {
            guard event.modifierFlags.contains(.command) else { return nil }
            return Self.performMenuKeyEquivalent(event) ? nil : event
        }
        guard col === terminal else { return event }
        if shell.dropsEscape(event) { return nil }
        Self.dismissAgentExitIfTyping(event, in: col)

        // Cmd+key: some go to PTY (Cmd+Backspace), rest to menu system
        if event.modifierFlags.contains(.command) {
            let bytes = KeyMapper.bytesForEvent(event)
            if !bytes.isEmpty {
                col.terminalSearch?.returnToPrompt()
                pty.sendRaw(bytes)
                return nil
            }
            // Route Cmd+keys through the menu directly — as of libghostty
            // c6843ec, AppTerminalView.performKeyEquivalent eagerly
            // consumes Cmd+key events for its own bindings before the
            // menu sees them, so Cmd+T/Cmd+arrow/etc. silently die if we
            // just return the event here. Mirror the WebView/Editor path
            // above: invoke the menu key equivalent and consume on hit.
            if Self.performMenuKeyEquivalent(event) {
                return nil
            }
            return event
        }

        if Self.resumeAwaitingAgentOnTyping(event, in: col) { return nil }

        // Shell exited — swallow input instead of writing to a dead PTY;
        // Enter (or keypad Enter) restarts the shell.
        if pty.hasExited {
            if event.keyCode == 0x24 || event.keyCode == 0x4C {
                col.restartShell()
            }
            return nil
        }

        // ALL other keys: send to PTY and ALWAYS consume.
        // Never let ghostty's keyDown handler see the event.
        let bytes = KeyMapper.bytesForEvent(event)
        if !bytes.isEmpty {
            // After a search jumped up the scrollback, typing returns
            // to the prompt first (Ghostty's scroll-to-bottom on
            // keystroke never runs: keys bypass it).
            col.terminalSearch?.returnToPrompt()
            pty.sendRaw(bytes)
        }
        return nil // ALWAYS consume — even if bytes is empty (modifier-only)
    }
}
