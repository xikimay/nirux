(function () {
  "use strict";

  var editor = null;
  var diffEditor = null;
  var diffMode = null;
  // path -> { model, cleanValue, contentListener, rendered, draft,
  // readingTop }. `rendered` and `draft` are Swift's word on the tab;
  // `readingTop`: where its reading view was scrolled.
  var models = {};
  var currentPath = null;
  var diffOriginalModel = null;
  var diffDecorationIds = { original: [], modified: [] };
  var diffDecorationTimer = null;
  var pierreDiffRoot = document.getElementById("pierre-diff");
  var pierreOriginalContent = "";
  var pierreGroupPayload = null;
  var pierreRenderTimer = null;
  var pendingMessages = [];
  var statusEl = document.getElementById("status");
  var markdownView = document.getElementById("markdown-view");
  // Per-tab view state (scroll + cursor) so switching tabs restores position.
  var viewStates = {};
  // Swift's history item -> its view as it left the screen, for when it
  // comes back: `code`, the code editor's; `readingTop` and `diffTop`,
  // the reading view's and the diff's scroll; `path`, `caret` and
  // `shown` (Swift's range), with `anchors` that follow their lines
  // through the edits made while it is away.
  var keptViews = {};
  var wordWrap = false;
  var minimapEnabled = false;
  var editorFontSize = 13;
  // saveID -> { path, content } for saves posted to Swift and not yet
  // answered (markSaved or saveRefused). markSaved adopts the content of
  // the save it acknowledges — not whatever the buffer holds when the ack
  // arrives, nor a later save Swift refused — or keystrokes would be
  // blessed as clean without ever reaching disk.
  var pendingSaves = {};
  var nextSaveID = 0;

  function postToSwift(message) {
    if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.nirux) {
      window.webkit.messageHandlers.nirux.postMessage(message);
    }
  }

  function setStatus(text) {
    if (!statusEl) return;
    statusEl.textContent = text;
    statusEl.classList.remove("hidden");
  }

  function hideStatus() {
    if (!statusEl) return;
    statusEl.classList.add("hidden");
  }

  // The active tab's own view: Monaco, or its Markdown rendered.
  function showEditorSurface() {
    var rendered = showsRendered();
    var editorRoot = document.getElementById("editor");
    var wasHidden = editorRoot.style.display === "none";
    // See showPierreDiffSurface.
    if (rendered && editorRoot.contains(document.activeElement)) document.activeElement.blur();
    editorRoot.style.display = rendered ? "none" : "block";
    markdownView.style.display = rendered ? "block" : "none";
    document.getElementById("diff-editor").style.display = "none";
    if (pierreDiffRoot) pierreDiffRoot.style.display = "none";
    if (rendered) {
      drawMarkdown();
      markdownView.scrollTop = models[currentPath].readingTop || 0;
    } else if (editor && wasHidden) {
      editor.layout();
    }
  }

  // The active tab is a Markdown file Swift shows rendered, and no diff
  // is over it.
  function showsRendered() {
    var entry = currentPath && models[currentPath];
    return !!entry && !!entry.rendered && diffMode === null;
  }

  function drawMarkdown() {
    markdownView.replaceChildren(window.MarkdownView.markdown(models[currentPath].model.getValue(), openLink));
  }

  // Swift checks the link again, then the browser opens it.
  function openLink(url) {
    postToSwift({ type: "openLink", url: url });
  }

  function focusShownView() {
    if (showsRendered()) markdownView.focus();
    else activeEditor().focus();
  }

  function adoptTabFlags(entry, payload) {
    entry.rendered = !!payload.rendered;
    entry.draft = !!payload.draft;
  }

  // A draft wraps, without line numbers; other tabs follow the wrap toggle.
  // No sticky scroll over shown lines: it would cover the context above.
  function applyTabOptions() {
    var entry = currentPath && models[currentPath];
    var draft = !!entry && !!entry.draft;
    editor.updateOptions({
      wordWrap: draft || wordWrap ? "on" : "off",
      lineNumbers: draft ? "off" : "on",
      stickyScroll: { enabled: !(entry && entry.shownRange) }
    });
  }

  // Lines above shown ones that stay in view.
  var shownRangeContext = 3;

  // An open's lines (nirux-show-code), highlighted. `id` is Swift's, for
  // when an edit in them ends the highlight.
  // `start` and `end` stay as asked (a file read again may have them);
  // `now`: the lines highlighted, where edits moved them.
  function markRange(path, start, end, id) {
    var entry = models[path];
    var model = entry.model;
    var last = Math.min(end, model.getLineCount());
    var first = Math.min(start, last);
    entry.shownRange = {
      id: id,
      start: start,
      end: end,
      now: { start: first, end: last },
      decorations: model.deltaDecorations([], [{
        range: new monaco.Range(first, 1, last, model.getLineMaxColumn(last)),
        options: {
          isWholeLine: true,
          // Lines added at either edge stay out of them.
          stickiness: monaco.editor.TrackedRangeStickiness.NeverGrowsWhenTypingAtEdges,
          className: "nirux-shown-range",
          linesDecorationsClassName: "nirux-shown-range-gutter",
          overviewRuler: { color: "#78A3F799", position: monaco.editor.OverviewRulerLane.Full }
        }
      }])
    };
  }

  // Swift's header names `before`: tells it once where the lines are now.
  function tellShownLinesMoved(path, before) {
    var shown = models[path].shownRange;
    if (shown.now.start !== before.start || shown.now.end !== before.end) tellShownLines(path, shown);
  }

  // The lines highlighted, the caret at their start with nothing
  // selected, a few lines above them in view.
  function showRange(target, start, end, id) {
    markRange(currentPath, start, end, id);
    tellShownLinesMoved(currentPath, { start: start, end: end });
    applyTabOptions();
    revealShownRange(target, models[currentPath].shownRange);
  }

  // `placed`: the line the caret was put on, until the user moves it.
  function revealShownRange(target, shown) {
    shown.placed = shown.now.start;
    target.setPosition({ lineNumber: shown.placed, column: 1 });
    target.setScrollTop(target.getTopForLineNumber(Math.max(1, shown.placed - shownRangeContext)));
  }

  // The file as it is on disk now, the caret and scroll where they were:
  // a reload isn't an edit, and lines just shown name this text (an agent
  // often writes the file, then shows it).
  function replaceText(path, content) {
    var entry = models[path];
    var shown = entry.shownRange;
    var target = path === currentPath ? activeEditor() : null;
    var view = target && target.saveViewState();
    // Shown before the file had them (an agent's open ahead of its write),
    // the caret still where it was put: shown again where they are.
    var position = target && target.getPosition();
    var reveal = !!shown && !shown.moved && (shown.now.start !== shown.start || shown.now.end !== shown.end)
      && !!position && position.lineNumber === shown.placed;
    entry.reloading = true;
    // Its decorations go with the text: the open card waits for its cards.
    setLineCardAside(entry.model);
    reanchorAfter(path, function () { entry.model.setValue(content); });
    entry.reloading = false;
    if (view) target.restoreViewState(view);
    if (!shown) return;
    entry.model.deltaDecorations(shown.decorations, []);
    // As asked until an edit moved them (the asked lines then hold other
    // text); only the file's end may have clamped them.
    var lines = shown.moved ? shown.now : shown;
    markRange(path, lines.start, lines.end, shown.id);
    entry.shownRange.moved = shown.moved;
    entry.shownRange.placed = shown.placed;
    tellShownLinesMoved(path, shown.now);
    if (reveal) revealShownRange(target, entry.shownRange);
  }

  // `tell`: an edit ended it, which Swift doesn't know yet.
  function clearShownRange(path, tell) {
    var entry = models[path];
    if (!entry || !entry.shownRange) return;
    var id = entry.shownRange.id;
    entry.model.deltaDecorations(entry.shownRange.decorations, []);
    entry.shownRange = null;
    if (path === currentPath) applyTabOptions();
    if (tell) postToSwift({ type: "shownRangeCleared", path: path, rangeID: id });
  }

  // Whether an edit touched the shown lines: its changes name the lines as
  // they were before it, as `now` does until it is moved along.
  function editsShownRange(path, entry, event) {
    var range = entry.model.getDecorationRange(entry.shownRange.decorations[0]);
    if (editTouchesLines(event, entry.shownRange.now, range)) return true;
    var now = entry.shownRange.now;
    if (now.start !== range.startLineNumber || now.end !== range.endLineNumber) {
      entry.shownRange.now = { start: range.startLineNumber, end: range.endLineNumber };
      entry.shownRange.moved = true;
      tellShownLines(path, entry.shownRange);
    }
    return false;
  }

  // Whether an edit touched `lines` as they were before it, `range` their
  // decoration after it (none: gone with them).
  function editTouchesLines(event, lines, range) {
    // Enter at the end of their last line leaves the highlight as long;
    // Enter inside it grows it.
    var asLong = !!range && range.endLineNumber - range.startLineNumber === lines.end - lines.start;
    var touched = event.changes.some(function (change) {
      var range = change.range;
      // Whole lines above taken out, or lines added above, the first shown
      // line as it was (Backspace at its start merges it: an edit).
      var above = range.endLineNumber === lines.start && range.endColumn === 1
        && (change.text === "" ? range.startColumn === 1 : /\n$/.test(change.text));
      // A line added below them: Enter at the end of the last.
      var below = asLong && range.startLineNumber === lines.end && range.endLineNumber === lines.end
        && range.startColumn === range.endColumn && /^(\r\n|\r|\n)/.test(change.text);
      return !above && !below && range.startLineNumber <= lines.end && range.endLineNumber >= lines.start;
    });
    return touched || !range;
  }

  // Swift's header names the lines highlighted, where an edit above or
  // the file's end put them.
  function tellShownLines(path, shown) {
    postToSwift({ type: "shownRangeMoved", path: path, rangeID: shown.id, start: shown.now.start, end: shown.now.end });
  }

  // Where the reading view was, before a diff or the source hides it.
  function keepReadingTop() {
    if (showsRendered()) models[currentPath].readingTop = markdownView.scrollTop;
  }

  function showMonacoDiffSurface() {
    document.getElementById("editor").style.display = "none";
    markdownView.style.display = "none";
    document.getElementById("diff-editor").style.display = "block";
    if (pierreDiffRoot) pierreDiffRoot.style.display = "none";
  }

  function showPierreDiffSurface() {
    // Hidden, Monaco would keep WebKit's selection in its textarea: the app
    // would see text with the keyboard and hand Cmd+Arrow to it instead of
    // the menu. Only a blur before the hide clears it.
    if (document.activeElement && document.activeElement.blur) document.activeElement.blur();
    document.getElementById("editor").style.display = "none";
    markdownView.style.display = "none";
    document.getElementById("diff-editor").style.display = "none";
    if (pierreDiffRoot) pierreDiffRoot.style.display = "block";
  }

  function reportDirtyFor(path) {
    var entry = models[path];
    if (!entry) return;
    var dirty = entry.model.getValue() !== entry.cleanValue;
    postToSwift({ type: "dirty", path: path, isDirty: dirty });
  }

  function languageFromPath(path) {
    var ext = (path.split(".").pop() || "").toLowerCase();
    switch (ext) {
      case "swift": return "swift";
      case "js": case "mjs": case "cjs": return "javascript";
      case "ts": case "tsx": return "typescript";
      case "jsx": return "javascript";
      case "json": return "json";
      case "md": case "markdown": return "markdown";
      case "html": case "htm": return "html";
      case "css": return "css";
      case "scss": return "scss";
      case "py": return "python";
      case "rb": return "ruby";
      case "go": return "go";
      case "rs": return "rust";
      case "c": case "h": return "c";
      case "cpp": case "cc": case "hpp": return "cpp";
      case "sh": case "bash": case "zsh": return "shell";
      case "yml": case "yaml": return "yaml";
      case "toml": return "ini";
      case "xml": case "plist": return "xml";
      case "sql": return "sql";
      default: return "plaintext";
    }
  }

  function ensureModel(path, content, lang) {
    if (models[path]) return models[path];
    var model = monaco.editor.createModel(content, lang);
    var entry = { model: model, cleanValue: content };
    // Listen on the model so dirty state updates whether the regular editor
    // or the diff editor's modified side is showing it.
    entry.contentListener = model.onDidChangeContent(function (event) {
      if (entry.shownRange && !entry.reloading && editsShownRange(path, entry, event)) clearShownRange(path, true);
      if (!entry.reloading) trackKeptLines(path, event);
      reportDirtyFor(path);
      if (diffMode === "monaco" && diffEditor && diffOriginalModel && currentPath === path) {
        scheduleDiffDecorations();
      } else if (diffMode === "pierre" && currentPath === path) {
        schedulePierreRender();
      } else if (currentPath === path && showsRendered() && !entry.reloading) {
        drawMarkdown();
      }
    });
    models[path] = entry;
    return entry;
  }

  function applyOpen(payload) {
    var path = payload.path;
    var content = payload.content || "";
    var lang = payload.language || languageFromPath(path);
    var reloaded = !!models[path];

    if (models[path]) {
      // Reload existing model — Swift detected an external change while the
      // buffer was clean. Edits it hasn't heard of yet stay: it hears they
      // exist, and asks.
      if (payload.keepEdits && models[path].model.getValue() !== models[path].cleanValue) {
        postToSwift({ type: "reloadRefused", path: path, version: models[path].version });
        reportDirtyFor(path);
        return;
      }
      // Adopt the new content as the new clean baseline, first: the change
      // then reports the buffer clean.
      models[path].cleanValue = content;
      models[path].version = payload.version;
      adoptTabFlags(models[path], payload);
      replaceText(path, content);
      monaco.editor.setModelLanguage(models[path].model, lang);
    } else {
      var entry = ensureModel(path, content, lang);
      entry.version = payload.version;
      adoptTabFlags(entry, payload);
    }
    if (payload.activate === false) return;
    // Read again under the tab's own diff: the diff redraws, and stays.
    if (reloaded && path === currentPath && diffMode !== null) return;
    switchToPath(path, payload.focus);
    if (typeof payload.line === "number" && payload.line > 0) {
      revealLine(payload.line, payload.column || 1, payload.endLine, payload.focus, payload.rangeID);
    }
  }

  // focus === false means "don't STEAL keyboard focus from elsewhere":
  // a user mid-keystroke in a terminal must not suddenly type into the
  // source file. If the editor itself already holds focus, keep focusing —
  // the model just changed under the caret, and focus must follow content
  // or the next keystroke edits an invisible buffer. So for the reading
  // view.
  function shouldFocus(target, focus) {
    if (focus !== false) return true;
    return (typeof target.hasTextFocus === "function" && target.hasTextFocus())
      || (markdownView.contains(document.activeElement) && document.hasFocus());
  }

  // `rangeID`: Swift's id for line..endLine, shown highlighted (showRange).
  // A one-line range is highlighted too. Any open ends the lines shown
  // before.
  function revealLine(line, column, endLine, focus, rangeID) {
    var target = activeEditor();
    if (!target) return;
    var refocus = shouldFocus(target, focus);
    var model = target.getModel();
    clearShownRange(currentPath, false);
    if (typeof rangeID === "number" && model) {
      showRange(target, line, endLine, rangeID);
      if (refocus) focusShownView();
      return;
    }
    if (model) line = Math.min(line, model.getLineCount());
    target.revealLineInCenter(line);
    target.setPosition({ lineNumber: line, column: column || 1 });
    if (refocus) focusShownView();
  }

  function activeEditor() {
    if (diffMode === "monaco" && diffEditor) return diffEditor.getModifiedEditor();
    return editor;
  }

  // Cmd+Arrow with the caret already at the edge it moves to: the key
  // navigates, as it does outside text, so the keyboard always has a way
  // out of the editor. Cmd+Left at column 1 and Cmd+Right at the line end
  // focus the column beside (on an indented line, column 1 once a Cmd+Left
  // got there: caretAtTextEdge); Cmd+Up on the first line and Cmd+Down on
  // the last switch workspace. With no column or workspace that way
  // (textEdgeDestinations), and elsewhere, Monaco moves the caret, and so
  // it does for a held key (a repeat never leaves), a selection or several
  // carets (the key acts on them) and Shift+Cmd+Arrow (it selects).
  // Monaco's widgets keep the chords they bind: the suggestion list's
  // Cmd+Up/Down, an inline suggestion's Cmd+Right, the code action menu's.
  // Edge -> its arrow, as KeyboardEvent.key and as Monaco's KeyCode name.
  var textEdgeArrows = {
    left: { key: "ArrowLeft", keyCode: "LeftArrow" },
    right: { key: "ArrowRight", keyCode: "RightArrow" },
    up: { key: "ArrowUp", keyCode: "UpArrow" },
    down: { key: "ArrowDown", keyCode: "DownArrow" }
  };
  // KeyboardEvent.key -> edge.
  var textEdgeOfKey = {};
  Object.keys(textEdgeArrows).forEach(function (edge) { textEdgeOfKey[textEdgeArrows[edge].key] = edge; });
  var textEdgeCommands = { left: "cursorHome", right: "cursorEnd", up: "cursorTop", down: "cursorBottom" };
  // Whether each edge key has somewhere to go (a column beside, a workspace
  // above or below), as the app tells just before it hands the page a
  // Cmd+Arrow. Until it does, everywhere: when there is nowhere, the app
  // has the page make the caret's move instead (moveCaretToTextEdge).
  var textEdgeDestinations = { left: true, right: true, up: true, down: true };
  var textEdgeWhen = "niruxCaretAtTextEdge && !suggestWidgetVisible && !inlineSuggestionVisible && !codeActionMenuVisible";
  // Code editor -> { contextKey: its niruxCaretAtTextEdge, cursorChanges }.
  var textEdgeStates = new WeakMap();
  // The last plain Cmd+Left Monaco moved the caret for: its editor, model
  // id, line and cursor changes before it. A tab switch that lands on 1:1
  // (a new tab, or one left there) fires no cursor change.
  var lastCaretHome = null;

  // The shown code editor whose text has the keyboard, if any: none while
  // a find or go-to-line field has it, or under the Pierre diff.
  function codeEditorWithCaret() {
    var shown = [];
    if (diffMode === "monaco" && diffEditor) {
      shown = [diffEditor.getModifiedEditor(), diffEditor.getOriginalEditor()];
    } else if (diffMode === null && editor) {
      shown = [editor];
    }
    for (var i = 0; i < shown.length; i++) {
      if (shown[i].hasTextFocus()) return shown[i];
    }
    return null;
  }

  function textEdgeState(target) {
    var state = textEdgeStates.get(target);
    if (!state) {
      state = { contextKey: target.createContextKey("niruxCaretAtTextEdge", false), cursorChanges: 0 };
      target.onDidChangeCursorSelection(function () { state.cursorChanges += 1; });
      textEdgeStates.set(target, state);
    }
    return state;
  }

  function caretAtTextEdge(target, edge) {
    var model = target.getModel();
    var selections = target.getSelections();
    if (!model || !selections || selections.length !== 1 || !selections[0].isEmpty()) return false;
    var line = selections[0].positionLineNumber;
    var column = selections[0].positionColumn;
    if (edge === "left") {
      if (column !== 1) return false;
      // 0 on a blank line.
      if (model.getLineFirstNonWhitespaceColumn(line) <= 1) return true;
      // Indented: from column 1, Monaco's Cmd+Left goes to the indent, so
      // column 1 is the edge only once a Cmd+Left put the caret there (an
      // open at a line, a search result, lands on column 1).
      return !!lastCaretHome && lastCaretHome.editor === target && lastCaretHome.modelId === model.id &&
        lastCaretHome.line === line && textEdgeState(target).cursorChanges === lastCaretHome.cursorChanges + 1;
    }
    if (edge === "right") return column === model.getLineMaxColumn(line);
    if (edge === "up") return line === 1;
    return line === model.getLineCount();
  }

  // Esc that nothing in the page took (Monaco's widgets, a selection and
  // the find field stop it first) asks the app to send a front editor back.
  window.addEventListener("keydown", function (event) {
    if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return;
    // A selection in the reading view takes it, as Monaco's does.
    var selection = window.getSelection();
    if (showsRendered() && selection && !selection.isCollapsed && markdownView.contains(selection.anchorNode)) {
      selection.removeAllRanges();
      event.preventDefault();
      return;
    }
    postToSwift({ type: "escapeKey" });
  });

  // Whether a ⌘ key is `letter` as the app's menu reads it
  // (WebContentKeyRouting.typesLetter): the letter typed, or on a layout
  // that types no Latin letter (Russian), the key in its place.
  function typesLetter(event, letter) {
    var key = String(event.key).toLowerCase();
    if (key === letter) return true;
    return !/^[\x00-\x7f]*$/.test(key) && event.code === "Key" + letter.toUpperCase();
  }

  // On a rendered tab, ⌘F asks Swift for its source, with Monaco's find;
  // ⌘S and ⌘P do what they do in Monaco.
  window.addEventListener("keydown", function (event) {
    if (!showsRendered() || event.defaultPrevented || event.isComposing) return;
    if (!event.metaKey || event.shiftKey || event.altKey || event.ctrlKey) return;
    if (typesLetter(event, "f")) postToSwift({ type: "findInSource", path: currentPath });
    else if (typesLetter(event, "s")) requestSave();
    else if (typesLetter(event, "p")) postToSwift({ type: "filePickerRequest" });
    else return;
    event.preventDefault();
  });

  // Each code editor's niruxCaretAtTextEdge, set as a key arrives, before
  // Monaco looks it up (capturing on the window, ahead of Monaco's own
  // listeners): true only on the editor with the caret, for a first press
  // of a plain Cmd+Arrow whose edge the caret is already at. Decided in the
  // page because the app only learns of the caret after the keys already
  // sent have moved it.
  window.addEventListener("keydown", function (event) {
    var edge = textEdgeOfKey[event.key];
    var plain = !!edge && event.metaKey && !event.shiftKey && !event.altKey && !event.ctrlKey &&
      !event.repeat && !event.isComposing;
    var target = plain ? codeEditorWithCaret() : null;
    var caretAtEdge = !!target && caretAtTextEdge(target, edge);
    var atEdge = caretAtEdge && textEdgeDestinations[edge];
    if (target && edge === "left") {
      // Only a Cmd+Left from before the edge, which Monaco moves toward
      // column 1 (at the edge, the key may move nothing at all). Any cursor
      // change since tells a later one it is stale.
      lastCaretHome = caretAtEdge
        ? null
        : {
          editor: target,
          modelId: target.getModel().id,
          line: target.getPosition().lineNumber,
          cursorChanges: textEdgeState(target).cursorChanges
        };
    }
    var editors = [editor];
    if (diffEditor) editors.push(diffEditor.getModifiedEditor(), diffEditor.getOriginalEditor());
    for (var i = 0; i < editors.length; i++) {
      if (!editors[i] || typeof editors[i].createContextKey !== "function") continue;
      var key = textEdgeState(editors[i]).contextKey;
      var value = atEdge && editors[i] === target;
      if (key.get() !== value) key.set(value);
    }
  }, true);

  // The Cmd+Arrow chords as keybindings that, while textEdgeWhen holds,
  // come before Monaco's caret moves: the app navigates. addCommand binds
  // page-wide, the diff editor's sides included.
  function bindTextEdgeKeys(target) {
    Object.keys(textEdgeArrows).forEach(function (edge) {
      target.addCommand(
        monaco.KeyMod.CtrlCmd | monaco.KeyCode[textEdgeArrows[edge].keyCode],
        function () { postToSwift({ type: "textEdgeKey", edge: edge }); },
        textEdgeWhen
      );
    });
  }

  // An edge key the app found nowhere to go with after all (it changed
  // after the app told the page, or never told it): the caret's move.
  function moveCaretToTextEdge(edge) {
    var target = codeEditorWithCaret();
    if (target && textEdgeCommands[edge]) target.trigger("keyboard", textEdgeCommands[edge], null);
  }

  // See shouldFocus for the focus === false contract. `viewKey`: a
  // history item's, whose view comes back.
  function switchToPath(path, focus, viewKey) {
    if (!editor) return;
    var entry = models[path];
    if (!entry) return;
    // Decide BEFORE the model swap — hasTextFocus is what makes an
    // agent-driven switch under a live editor caret re-focus, so focus
    // keeps following content instead of typing into a hidden buffer.
    var refocus = shouldFocus(editor, focus);
    // Switching to a different file always exits diff mode — the diff is
    // pinned to a single path and showing two files side-by-side from one
    // tab bar is more confusing than helpful.
    if (diffMode) exitDiff(focus);
    // Save where we were in the file we're leaving.
    if (currentPath && models[currentPath]) {
      viewStates[currentPath] = editor.saveViewState();
      keepReadingTop();
    }
    closeLineCard();
    if (path !== currentPath) lineCardAgain = null;
    hoverLineCard(0);
    currentPath = path;
    editor.setModel(entry.model);
    applyTabOptions();
    if (viewStates[path]) {
      editor.restoreViewState(viewStates[path]);
    }
    var kept = viewKey && keptViews[viewKey];
    if (kept && kept.code) {
      editor.restoreViewState(shiftedView(kept.code, anchoredCaret(kept) - kept.caret));
      entry.readingTop = kept.readingTop;
    }
    showEditorSurface();
    if (refocus) focusShownView();
    postToSwift({ type: "ready", path: path });
    reportDirtyFor(path);
  }

  // `group`: a group of diffs, which only has its scroll.
  function keepView(key, group) {
    forgetView(key);
    var kept = { diffTop: diffMode === "pierre" || diffMode === "pierre-group" ? pierreDiffRoot.scrollTop : 0 };
    var entry = !group && currentPath && models[currentPath];
    if (entry && editor) {
      keepReadingTop();
      kept.path = currentPath;
      kept.code = activeEditor().saveViewState();
      kept.readingTop = entry.readingTop || 0;
      kept.caret = kept.code && kept.code.cursorState[0] ? kept.code.cursorState[0].position.lineNumber : 1;
      var shown = entry.shownRange;
      kept.shown = shown && {
        id: shown.id, start: shown.start, end: shown.end, now: { start: shown.now.start, end: shown.now.end }, moved: !!shown.moved, placed: shown.placed
      };
      anchor(kept, kept.caret);
    }
    keptViews[key] = kept;
  }

  function forgetView(key) {
    var kept = keptViews[key];
    if (kept && kept.anchors && models[kept.path]) models[kept.path].model.deltaDecorations(kept.anchors, []);
    delete keptViews[key];
  }

  // The keys of `path`'s kept views.
  function keptKeysOf(path) {
    return Object.keys(keptViews).filter(function (key) { return keptViews[key].path === path && keptViews[key].anchors; });
  }

  // Swift's ⋯ names an item's lines: where they are now, or none.
  function tellKeptLines(key, shown) {
    postToSwift(shown ? { type: "keptLines", key: key, start: shown.now.start, end: shown.now.end } : { type: "keptLines", key: key });
  }

  // Unseen decorations on the caret's line and the shown lines, which
  // edits move as they move the highlight.
  function anchor(kept, caret) {
    var model = models[kept.path].model;
    var line = Math.min(Math.max(caret, 1), model.getLineCount());
    var spans = [{ start: line, end: line }].concat(kept.shown ? [kept.shown.now] : []);
    kept.anchors = model.deltaDecorations(kept.anchors || [], spans.map(function (span) {
      return {
        range: new monaco.Range(span.start, 1, span.end, model.getLineMaxColumn(span.end)),
        options: { stickiness: monaco.editor.TrackedRangeStickiness.NeverGrowsWhenTypingAtEdges }
      };
    }));
  }

  function anchoredCaret(kept) {
    var range = models[kept.path].model.getDecorationRange(kept.anchors[0]);
    return range ? range.startLineNumber : kept.caret;
  }

  // A code editor's view state, `delta` lines further down.
  function shiftedView(view, delta) {
    if (!delta) return view;
    var shifted = JSON.parse(JSON.stringify(view));
    var move = function (position) { if (position) position.lineNumber = Math.max(1, position.lineNumber + delta); };
    (shifted.cursorState || []).forEach(function (cursor) {
      move(cursor.position);
      move(cursor.selectionStart);
    });
    if (shifted.viewState) move(shifted.viewState.firstPosition);
    return shifted;
  }

  // An edit moves the shown lines of `path`'s items away, or ends them when
  // it touches them, as editsShownRange does on screen.
  function trackKeptLines(path, event) {
    keptKeysOf(path).forEach(function (key) {
      var kept = keptViews[key];
      var shown = kept.shown;
      if (!shown) return;
      var range = models[path].model.getDecorationRange(kept.anchors[1]);
      if (editTouchesLines(event, shown.now, range)) {
        kept.shown = null;
        tellKeptLines(key, null);
      } else if (range.startLineNumber !== shown.now.start || range.endLineNumber !== shown.now.end) {
        shown.now = { start: range.startLineNumber, end: range.endLineNumber };
        shown.moved = true;
        tellKeptLines(key, shown);
      }
    });
  }

  // A reload replaces the text, and the anchors with it: they go back on
  // the lines they were on, the shown ones as replaceText puts a highlight.
  function reanchorAfter(path, replace) {
    var keys = keptKeysOf(path);
    var carets = keys.map(function (key) { return anchoredCaret(keptViews[key]); });
    replace();
    var last = models[path].model.getLineCount();
    keys.forEach(function (key, index) {
      var view = keptViews[key];
      var shown = view.shown;
      var lines = shown && (shown.moved ? shown.now : shown);
      if (shown) {
        shown.now = { start: Math.min(lines.start, last, lines.end), end: Math.min(lines.end, last) };
        tellKeptLines(key, shown);
      }
      anchor(view, carets[index]);
    });
  }

  // The lines a history item showed, highlighted again where edits took
  // them, the header told; none for null, or once an edit touched them.
  function restoreShownRange(path, range, viewKey) {
    var entry = models[path];
    if (!entry) return;
    // Still highlighted, where edits and reloads took it.
    if (range && entry.shownRange && entry.shownRange.id === range.id) return tellShownLinesMoved(path, range);
    clearShownRange(path, false);
    if (!range) return;
    var kept = viewKey && keptViews[viewKey];
    var shown = kept && kept.anchors ? kept.shown : { id: range.id, start: range.start, end: range.end, moved: false };
    if (!shown || shown.id !== range.id) {
      postToSwift({ type: "shownRangeCleared", path: path, rangeID: range.id });
      return;
    }
    var lines = shown.moved ? shown.now : shown;
    markRange(path, lines.start, lines.end, shown.id);
    entry.shownRange.moved = shown.moved;
    entry.shownRange.placed = shown.placed;
    tellShownLinesMoved(path, range);
    if (path === currentPath) applyTabOptions();
  }

  // A diff drawn again for a history item: where it was left, in the
  // viewer that drew it (pierre's, or Monaco's: a draft's, pierre's fallback).
  function restoreDiffPlace(kept) {
    if (!kept) return;
    if (diffMode === "pierre") pierreDiffRoot.scrollTop = kept.diffTop;
    if (diffMode !== "monaco" || !kept.code) return;
    var view = shiftedView(kept.code, anchoredCaret(kept) - kept.caret);
    diffEditor.getModifiedEditor().restoreViewState(view);
    // Its diff, worked out later, puts it back at the top: again then.
    var once = diffEditor.onDidUpdateDiff(function () {
      once.dispose();
      if (diffMode === "monaco") diffEditor.getModifiedEditor().restoreViewState(view);
    });
  }

  // Which of `paths` hold edits: Swift closes only the others.
  function reportUnsaved(requestID, paths) {
    var held = paths.filter(function (path) { return models[path] && models[path].model.getValue() !== models[path].cleanValue; });
    postToSwift({ type: "unsavedAmong", requestID: requestID, paths: held });
  }

  function closeTab(path) {
    var entry = models[path];
    if (!entry) return;
    if (entry.contentListener) entry.contentListener.dispose();
    if (openLineCard && openLineCard.model === entry.model) closeLineCard();
    if (lineCardAgain && lineCardAgain.model === entry.model) lineCardAgain = null;
    if (lineCardRequest && lineCardRequest.path === path) lineCardRequest = null;
    if (lineCardHover.model === entry.model) hoverLineCard(0);
    entry.model.dispose();
    delete models[path];
    delete viewStates[path];
    Object.keys(pendingSaves).forEach(function (saveID) {
      if (pendingSaves[saveID].path === path) delete pendingSaves[saveID];
    });
    if (currentPath === path) {
      currentPath = null;
      if (diffMode === null) showEditorSurface();
    }
  }

  // Swift's toggle between a Markdown tab's source and its rendered text;
  // `find`: Monaco's find then opens, as ⌘F asked.
  function setRendered(path, rendered, find) {
    var entry = models[path];
    if (!entry) return;
    // Monaco's find field, say.
    var hadFocus = !!document.activeElement && document.activeElement !== document.body;
    if (path === currentPath) keepReadingTop();
    entry.rendered = !!rendered;
    if (path !== currentPath || diffMode !== null) return;
    showEditorSurface();
    if (hadFocus || find) focusShownView();
    if (find && !rendered) editor.getAction("actions.find").run();
  }

  function markSaved(path, saveID) {
    var pending = pendingSaves[saveID];
    delete pendingSaves[saveID];
    var entry = models[path];
    if (!entry || !pending) return;
    entry.cleanValue = pending.content;
    reportDirtyFor(path);
  }

  function splitLines(text) {
    return (text || "").split(/\r\n|\r|\n/);
  }

  // The lines each side's editor marks: [{ type: "delete" | "insert", line, count }].
  function lineDiffOps(originalText, modifiedText) {
    var ops = [];
    var originalLine = 1;
    var modifiedLine = 1;
    DiffText.lineScript(splitLines(originalText), splitLines(modifiedText), DiffText.work.typing).forEach(function (run) {
      if (run.type === "delete") ops.push({ type: "delete", line: originalLine, count: run.count });
      if (run.type === "insert") ops.push({ type: "insert", line: modifiedLine, count: run.count });
      if (run.type !== "insert") originalLine += run.count;
      if (run.type !== "delete") modifiedLine += run.count;
    });
    return ops;
  }

  function decorationFor(op) {
    var kind = op.type === "insert" ? "insert" : "delete";
    return {
      range: new monaco.Range(op.line, 1, op.line + op.count - 1, 1),
      options: {
        isWholeLine: true,
        className: "nirux-diff-line-" + kind,
        linesDecorationsClassName: "nirux-diff-gutter-" + kind,
        marginClassName: "nirux-diff-margin-" + kind,
        lineNumberClassName: "nirux-diff-line-number-" + kind,
        zIndex: 20
      }
    };
  }

  function clearDiffDecorations() {
    if (!diffEditor) {
      diffDecorationIds = { original: [], modified: [] };
      return;
    }
    diffDecorationIds.original = diffEditor.getOriginalEditor()
      .deltaDecorations(diffDecorationIds.original, []);
    diffDecorationIds.modified = diffEditor.getModifiedEditor()
      .deltaDecorations(diffDecorationIds.modified, []);
  }

  function scheduleDiffDecorations() {
    if (diffDecorationTimer) window.clearTimeout(diffDecorationTimer);
    diffDecorationTimer = window.setTimeout(function () {
      diffDecorationTimer = null;
      applyDiffDecorations();
    }, 0);
  }

  function applyDiffDecorations() {
    if (!diffEditor || !diffOriginalModel || !currentPath || !models[currentPath]) return;
    var originalDecorations = [];
    var modifiedDecorations = [];
    var ops = lineDiffOps(diffOriginalModel.getValue(), models[currentPath].model.getValue());
    for (var i = 0; i < ops.length; i++) {
      if (ops[i].type === "insert") {
        modifiedDecorations.push(decorationFor(ops[i]));
      } else {
        originalDecorations.push(decorationFor(ops[i]));
      }
    }
    diffDecorationIds.original = diffEditor.getOriginalEditor()
      .deltaDecorations(diffDecorationIds.original, originalDecorations);
    diffDecorationIds.modified = diffEditor.getModifiedEditor()
      .deltaDecorations(diffDecorationIds.modified, modifiedDecorations);
  }

  // `takesKeyboard` false: a redraw nobody asked for (an agent's write).
  function enterMonacoDiff(path, originalContent, takesKeyboard) {
    var entry = models[path];
    if (!entry) return;
    keepReadingTop();
    if (diffMode === "pierre" || diffMode === "pierre-group") exitPierreDiff();
    diffMode = "monaco";
    clearDiffDecorations();
    if (diffOriginalModel) { diffOriginalModel.dispose(); diffOriginalModel = null; }
    diffOriginalModel = monaco.editor.createModel(
      originalContent || "",
      entry.model.getLanguageId()
    );
    if (!diffEditor) {
      diffEditor = monaco.editor.createDiffEditor(document.getElementById("diff-editor"), {
        theme: "nirux-dark",
        automaticLayout: true,
        fontFamily: "ui-monospace, SF Mono, Menlo, monospace",
        // Inherit the live toggles — the diff editor is created lazily, so
        // hardcoding these would desync it from zoom/wrap/minimap state.
        fontSize: editorFontSize,
        wordWrap: wordWrap ? "on" : "off",
        minimap: { enabled: minimapEnabled },
        renderLineHighlight: "none",
        scrollbar: { alwaysConsumeMouseWheel: false },
        renderSideBySide: true,
        useInlineViewWhenSpaceIsLimited: false,
        enableSplitViewResizing: true,
        renderIndicators: true,
        hideUnchangedRegions: {
          enabled: true,
          contextLineCount: 4,
          minimumLineCount: 24,
          revealLineCount: 12
        },
        originalEditable: false,
        readOnly: false,
        ignoreTrimWhitespace: false
      });
      // Cmd+S on the modified side saves the buffer just like the regular
      // editor — without re-binding here it would no-op while in diff mode.
      diffEditor.getModifiedEditor().addCommand(
        monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyS,
        function () { requestSave(); }
      );
      bindZoomCommands(diffEditor.getModifiedEditor());
      diffEditor.getModifiedEditor().addCommand(
        monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyF,
        function () { diffEditor.getModifiedEditor().getAction("actions.find").run(); }
      );
      diffEditor.getModifiedEditor().addCommand(
        monaco.KeyMod.CtrlCmd | monaco.KeyMod.Alt | monaco.KeyCode.Enter,
        function () { postToSwift({ type: "sendSelectionShortcut" }); },
        "!findWidgetVisible"
      );
      // F7 / Shift+F7 — jump between diff hunks (VS Code's diff navigation keys).
      diffEditor.getModifiedEditor().addCommand(
        monaco.KeyCode.F7,
        function () { goToDiffHunk("next"); }
      );
      diffEditor.getModifiedEditor().addCommand(
        monaco.KeyMod.Shift | monaco.KeyCode.F7,
        function () { goToDiffHunk("previous"); }
      );
    }
    diffEditor.setModel({ original: diffOriginalModel, modified: entry.model });
    showMonacoDiffSurface();
    hideStatus();
    diffEditor.layout();
    scheduleDiffDecorations();
    window.setTimeout(function () {
      diffEditor.layout();
      applyDiffDecorations();
    }, 0);
    if (takesKeyboard !== false) diffEditor.getModifiedEditor().focus();
    tellDiffViewer(path, "monaco");
  }

  function exitMonacoDiff() {
    if (!diffEditor) return;
    clearDiffDecorations();
    if (diffDecorationTimer) {
      window.clearTimeout(diffDecorationTimer);
      diffDecorationTimer = null;
    }
    document.getElementById("diff-editor").style.display = "none";
    diffEditor.setModel(null);
    if (diffOriginalModel) { diffOriginalModel.dispose(); diffOriginalModel = null; }
  }

  function enterPierreDiff(path, originalContent) {
    var entry = models[path];
    if (!entry) return;
    if (!window.NiruxPierreDiff || !pierreDiffRoot) {
      enterMonacoDiff(path, originalContent);
      return;
    }

    keepReadingTop();
    if (diffMode === "monaco") exitMonacoDiff();
    diffMode = "pierre";
    pierreOriginalContent = originalContent || "";
    pierreGroupPayload = null;
    renderPierreDiff(true);
    if (diffMode === "pierre") tellDiffViewer(path, "pierre");
  }

  // Swift's header names highlighted lines over Monaco's diff only.
  function tellDiffViewer(path, viewer) {
    postToSwift({ type: "diffViewer", path: path, viewer: viewer });
  }

  // `kept`: a history item's view, back at its scroll.
  function enterPierreDiffGroup(payload, kept) {
    if (!window.NiruxPierreDiff || !pierreDiffRoot) return;
    keepReadingTop();
    if (diffMode === "monaco") exitMonacoDiff();
    diffMode = "pierre-group";
    pierreOriginalContent = "";
    pierreGroupPayload = payload || { files: [] };
    renderPierreDiffGroup(kept ? kept.diffTop : 0);
  }

  function schedulePierreRender() {
    if (pierreRenderTimer) window.clearTimeout(pierreRenderTimer);
    pierreRenderTimer = window.setTimeout(function () {
      pierreRenderTimer = null;
      renderPierreDiff(false);
    }, 80);
  }

  // The diffs on screen, drawn as Branch Review draws them (pierre's
  // createReview: unified, one file after another). `diffHolder`: a tab's
  // own file, drawn again in place as its buffer changes.
  var diffReview = null;
  var diffHolder = null;
  // Counts the diffs drawn: a group still being diffed stops at the next.
  var diffGeneration = 0;

  // A tab's own diff: its tab names the file, so no row of its own.
  // `takesKeyboard`: a fallback to Monaco's diff takes the keyboard, as
  // the open does; a redraw's doesn't.
  function renderPierreDiff(takesKeyboard) {
    if (diffMode !== "pierre" || !currentPath || !models[currentPath]) return;
    // The keyboard in the surface (a file's row) goes with it to Monaco's
    // diff, should it fall back: it would stay on a hidden node.
    var keyboardInside = pierreDiffRoot.contains(document.activeElement);
    showPierreDiffSurface();
    var drawn;
    try {
      var file = { path: currentPath, hunks: DiffText.hunks(pierreOriginalContent, models[currentPath].model.getValue()) };
      drawn = diffReview && diffHolder && file.hunks.length > 0 ? redrawFile(diffHolder, file) : drawOwnDiff(file);
    } catch (error) {
      postDiffFailure(error);
      drawn = false;
    }
    // pierre couldn't draw it: Monaco's diff instead.
    if (!drawn) enterMonacoDiff(currentPath, pierreOriginalContent, takesKeyboard || keyboardInside);
  }

  // Several files (Uncommitted Changes, a branch, a checkpoint): its tab
  // names the group, each file has a row.
  function renderPierreDiffGroup(top) {
    if (diffMode !== "pierre-group" || !pierreGroupPayload) return;
    showPierreDiffSurface();
    if (pierreGroupPayload.loading) {
      destroyDiffReview();
      pierreDiffRoot.replaceChildren();
      setStatus("Preparing diffs…");
      return;
    }
    // A checkpoint's files come with their hunks, others with both texts.
    drawGroup((pierreGroupPayload.files || []).map(function (file) {
      return { path: file.path || file.name || "", hunks: file.hunks, original: file.original, modified: file.modified, note: file.note };
    }), pierreGroupPayload.notes || [], pierreGroupPayload.warning, top);
  }

  // A tab's own file (no row: its tab names it), drawn at once: pierre
  // fills in what the viewport shows. False when pierre couldn't draw it.
  function drawOwnDiff(file) {
    var stack = startDiffs([]);
    if (file.hunks.length === 0) {
      stack.appendChild(diffNote("No changes"));
      return true;
    }
    var drawn = appendFile(stack, file, false);
    diffHolder = stack.lastChild;
    return drawn;
  }

  // A group's files, one after another under a row each, those that
  // changed only: each diffed in turn, the page answering between them.
  // `files`: { path, hunks }, { path, original, modified }, or for one Swift
  // didn't read, { path, note }; `notes`: files left out, under `warning`.
  // `top`: where it is scrolled to once drawn.
  function drawGroup(files, notes, warning, top) {
    var stack = startDiffs(warning ? [warning].concat(notes) : notes);
    var generation = diffGeneration;
    var index = 0;
    var shown = 0;
    (function next() {
      if (generation !== diffGeneration) return;
      var until = Date.now() + 30;
      while (index < files.length && Date.now() < until) {
        var file = files[index++];
        try {
          var hunks = file.hunks || (file.note ? [] : DiffText.hunks(file.original, file.modified));
          if (hunks.length === 0 && !file.note) continue;
          shown++;
          appendFile(stack, { path: file.path, hunks: hunks, note: file.note }, true);
        } catch (error) {
          stack.appendChild(diffNote("Nirux couldn’t draw the diff of " + file.path + "."));
          postDiffFailure(error);
        }
      }
      if (index < files.length) return window.setTimeout(next, 0);
      if (shown === 0 && notes.length === 0) stack.appendChild(diffNote("No changes"));
      if (top) pierreDiffRoot.scrollTop = top;
    })();
  }

  // An empty surface for diffs, `notes` on top.
  function startDiffs(notes) {
    destroyDiffReview();
    hideStatus();
    var stack = document.createElement("div");
    stack.className = "nirux-diff-stack";
    pierreDiffRoot.replaceChildren(stack);
    pierreDiffRoot.scrollTop = 0;
    notes.forEach(function (note) { stack.appendChild(diffNote(note)); });
    return stack;
  }

  function appendFile(stack, file, named) {
    if (!diffReview) {
      diffReview = window.NiruxPierreDiff.createReview(pierreDiffRoot, {
        fontSize: editorFontSize,
        lineHeight: Math.round(editorFontSize * 1.54)
      });
    }
    var holder = document.createElement("div");
    holder.className = "nirux-diff-file";
    if (named) stack.appendChild(fileRow(file, holder));
    stack.appendChild(holder);
    if (!file.note) return drawFile(holder, file);
    holder.appendChild(diffNote(file.note));
    return true;
  }

  // False when pierre couldn't draw it.
  function drawFile(holder, file) {
    try {
      diffReview.renderFile(holder, { path: file.path, hunks: file.hunks });
      return true;
    } catch (error) {
      holder.replaceChildren(diffNote("Nirux couldn’t draw this file’s diff."));
      postDiffFailure(error);
      return false;
    }
  }

  // pierre empties the file before it draws it again: the reader stays
  // where they were.
  function redrawFile(holder, file) {
    var top = pierreDiffRoot.scrollTop;
    var drawn = drawFile(holder, file);
    pierreDiffRoot.scrollTop = top;
    return drawn;
  }

  function postDiffFailure(error) {
    postToSwift({ type: "error", message: "Pierre diff failed: " + String(error) });
  }

  function diffNote(text) {
    var note = document.createElement("div");
    note.className = "nirux-diff-note";
    note.textContent = text;
    return note;
  }

  // A group's row for one file: its folder and name, its lines added and
  // removed; a click folds its diff.
  function fileRow(file, holder) {
    var path = window.ReviewPage.splitPath(file.path);
    var counts = DiffText.lineCounts(file.hunks);
    var row = document.createElement("button");
    row.type = "button";
    row.className = "nirux-pierre-file-header";
    row.setAttribute("aria-expanded", "true");
    var chevron = document.createElement("span");
    chevron.className = "nirux-pierre-file-chevron";
    chevron.textContent = "▾";
    var folder = document.createElement("span");
    folder.className = "nirux-pierre-file-folder";
    // Cut at its start (the box runs right to left), read left to right.
    folder.appendChild(document.createElement("bdi")).textContent = path.folder;
    var name = document.createElement("span");
    name.className = "nirux-pierre-file-title";
    name.textContent = path.name;
    var added = document.createElement("span");
    added.className = "nirux-pierre-file-added";
    added.textContent = "+" + counts.added;
    var removed = document.createElement("span");
    removed.className = "nirux-pierre-file-removed";
    removed.textContent = "−" + counts.removed;
    row.append(chevron, folder, name);
    if (!file.note) row.append(added, removed);
    row.addEventListener("click", function () {
      holder.hidden = !holder.hidden;
      row.classList.toggle("collapsed", holder.hidden);
      row.setAttribute("aria-expanded", holder.hidden ? "false" : "true");
      chevron.textContent = holder.hidden ? "▸" : "▾";
      // pierre draws what comes into view as the root scrolls.
      pierreDiffRoot.dispatchEvent(new Event("scroll"));
    });
    return row;
  }

  function destroyDiffReview() {
    diffGeneration++;
    if (diffReview) diffReview.destroy();
    diffReview = null;
    diffHolder = null;
  }

  function exitPierreDiff() {
    if (pierreRenderTimer) {
      window.clearTimeout(pierreRenderTimer);
      pierreRenderTimer = null;
    }
    pierreOriginalContent = "";
    pierreGroupPayload = null;
    destroyDiffReview();
    if (pierreDiffRoot) {
      pierreDiffRoot.replaceChildren();
      pierreDiffRoot.style.display = "none";
    }
  }

  function exitDiff(focus) {
    if (diffMode === "monaco") {
      exitMonacoDiff();
    } else if (diffMode === "pierre" || diffMode === "pierre-group") {
      exitPierreDiff();
    }
    diffMode = null;
    showEditorSurface();
    hideStatus();
    if (editor) {
      editor.layout();
      if (focus !== false) focusShownView();
    }
  }

  function goToDiffHunk(direction) {
    if (!diffEditor) return;
    // IDiffEditor.goToDiff is the modern API; older Monaco builds only have
    // the accessible diff-review actions, which also move the cursor.
    if (typeof diffEditor.goToDiff === "function") {
      diffEditor.goToDiff(direction);
      return;
    }
    var actionId = direction === "next"
      ? "editor.action.diffReview.next"
      : "editor.action.diffReview.prev";
    var action = diffEditor.getModifiedEditor().getAction(actionId);
    if (action) action.run();
  }

  function postSave(path, entry, requestID) {
    var content = entry.model.getValue();
    nextSaveID++;
    pendingSaves[nextSaveID] = { path: path, content: content };
    postToSwift({ type: "save", path: path, content: content, version: entry.version, saveID: nextSaveID, requestID: requestID });
  }

  function requestSave() {
    if (!currentPath || diffMode === "pierre-group") return;
    var entry = models[currentPath];
    if (!entry) return;
    postSave(currentPath, entry);
  }

  // Save msg.paths, or every dirty buffer when it has none. Each save goes
  // through the same Swift round-trip as Cmd+S (write + markSaved per path).
  // skipPaths carries buffers Swift knows changed on disk while dirty —
  // writing those would clobber the external change. Then Swift hears that
  // every save of msg.requestID is posted.
  function saveBuffers(msg) {
    var skip = {};
    (msg.skipPaths || []).forEach(function (path) { skip[path] = true; });
    (msg.paths || Object.keys(models)).forEach(function (path) {
      var entry = models[path];
      if (!entry || skip[path]) return;
      if (!msg.paths && entry.model.getValue() === entry.cleanValue) return;
      postSave(path, entry, msg.requestID);
    });
    if (msg.requestID !== undefined) postToSwift({ type: "savedAll", requestID: msg.requestID });
  }

  function applyFontSize() {
    if (editor) editor.updateOptions({ fontSize: editorFontSize });
    if (diffEditor) diffEditor.updateOptions({ fontSize: editorFontSize });
  }

  function zoomFont(delta) {
    editorFontSize = Math.max(8, Math.min(32, editorFontSize + delta));
    applyFontSize();
  }

  function resetFontZoom() {
    editorFontSize = 13;
    applyFontSize();
  }

  function bindZoomCommands(target) {
    target.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.Equal, function () { zoomFont(1); });
    target.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.Minus, function () { zoomFont(-1); });
    target.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.Digit0, function () { resetFontZoom(); });
  }

  // A draft's own editor wraps whatever the toggle says; a diff over it
  // follows the toggle.
  function toggleWordWrap() {
    wordWrap = !wordWrap;
    if (editor) applyTabOptions();
    if (diffEditor) diffEditor.updateOptions({ wordWrap: wordWrap ? "on" : "off" });
  }

  function toggleMinimap() {
    minimapEnabled = !minimapEnabled;
    if (editor) editor.updateOptions({ minimap: { enabled: minimapEnabled } });
    if (diffEditor) diffEditor.updateOptions({ minimap: { enabled: minimapEnabled } });
  }

  // Swift asks for the current selection (send-to-agent flow). Always
  // reply — an empty payload tells the Swift side to no-op.
  function reportSelection(requestID) {
    var target = activeEditor();
    var model = target && target.getModel();
    var sel = target && target.getSelection();
    // Pierre diff modes render outside Monaco: the regular editor is
    // hidden but keeps its pre-diff selection — never paste that.
    var pierreActive = diffMode && diffMode !== "monaco";
    if (pierreActive || showsRendered() || !currentPath || !model || !sel || sel.isEmpty()) {
      postToSwift({ type: "selection", requestID: requestID, path: "" });
      return;
    }
    // A full-line selection parks the cursor on column 1 of the next
    // line; that line contributes no content, so drop it from the range.
    var endLine = sel.endLineNumber;
    if (sel.endColumn === 1 && endLine > sel.startLineNumber) endLine -= 1;
    postToSwift({
      type: "selection",
      requestID: requestID,
      path: currentPath,
      text: model.getValueInRange(sel),
      startLine: sel.startLineNumber,
      endLine: endLine
    });
  }

  // "Why This Line?" (WhyThisLine.swift): the lines agents wrote, each
  // with its moment, from Swift. Hovering such a line puts ✻ before its
  // number; a click on ✻, or the context menu, shows its card under it.
  var lineCardHover = { model: null, line: 0, ids: [] };
  // { card, id: its decoration, line: where it opened, model, zone, whole }
  var openLineCard = null;
  // The card open when its file's text was replaced, shown again once its
  // cards are read again: { model, line, messageID, text, whole }.
  var lineCardAgain = null;
  var lineCardKey = null;
  var lineCardOpenKey = null;
  // The card read asked for: { id, path, text }.
  var lineCardRequest = null;
  var lineCardRequests = 0;
  // Questions asked of a line's author (LineAuthor.swift), by `lineAuthorKey`:
  // { phase: costing | cost | asking | answer | failed | cancelled, question,
  //   cost, answer, costUSD, message }.
  var lineAuthorAsks = {};

  // `lines`: [{ line, text }], the lines a session of the space may have
  // written. A card's moment is read when it first shows (`requestLineCard`).
  function setLineMarks(path, lines) {
    var entry = models[path];
    if (!entry) return;
    var model = entry.model;
    setLineCardAside(model);
    var again = lineCardAgain && lineCardAgain.model === model ? lineCardAgain : null;
    if (again) lineCardAgain = null;
    if (lineCardHover.model === model) hoverLineCard(0);
    // The card asked for reads on while its line is still marked.
    var request = lineCardRequest;
    if (request && request.path === path && !lines.some(function (mark) { return mark.text === request.text; })) lineCardRequest = null;
    // What a read found, or that it found nothing, stays with its text,
    // which the file holds once.
    var read = {};
    Object.keys(entry.lineCards || {}).forEach(function (id) {
      var card = entry.lineCards[id];
      if (card.moment || card.missing) read[card.text] = card;
    });
    // Lines as blamed only: the text may have moved while they were read.
    var kept = lines.filter(function (mark) {
      return mark.line <= model.getLineCount() && model.getLineContent(mark.line) === mark.text;
    });
    var ids = model.deltaDecorations(Object.keys(entry.lineCards || {}), kept.map(function (mark) {
      return {
        range: new monaco.Range(mark.line, 1, mark.line, model.getLineMaxColumn(mark.line)),
        options: { stickiness: monaco.editor.TrackedRangeStickiness.NeverGrowsWhenTypingAtEdges }
      };
    }));
    entry.lineCards = {};
    ids.forEach(function (id, index) {
      var text = kept[index].text;
      var before = read[text];
      entry.lineCards[id] = {
        id: id, text: text, moment: before ? before.moment : null, turns: before ? before.turns : 0, missing: !!before && !!before.missing
      };
    });
    if (path !== currentPath) return;
    updateLineCardKey();
    // The card open before shows again on its text's line, and takes the
    // keyboard back unless the user went on elsewhere while marks were read.
    if (!again) return;
    for (var index = 0; index < kept.length; index++) {
      if (kept[index].text !== again.text) continue;
      showLineCard(entry.lineCards[ids[index]], kept[index].line, again.whole);
      var active = document.activeElement;
      if (again.focused && (!active || active === document.body)) focusLineCard(again.caret);
      return;
    }
  }

  // Asks Swift for the moment of `card` (WhyThisLine.cards): the only read of
  // a conversation, one at a time.
  function requestLineCard(card) {
    if (lineCardRequest && lineCardRequest.path === currentPath && lineCardRequest.text === card.text) return;
    lineCardRequest = { id: ++lineCardRequests, path: currentPath, text: card.text };
    postToSwift({ type: "lineCardRead", path: currentPath, text: card.text, requestID: lineCardRequest.id });
  }

  // `cards`: { moments, lines }, each line naming its moment by index: the
  // card asked for, and the lines its session wrote in that commit.
  function receiveLineCards(msg) {
    if (!lineCardRequest || lineCardRequest.id !== msg.requestID) return;
    var request = lineCardRequest;
    lineCardRequest = null;
    var entry = models[msg.path];
    if (!entry || !entry.lineCards) return;
    var byText = {};
    msg.cards.lines.forEach(function (line) { byText[line.text] = line; });
    Object.keys(entry.lineCards).forEach(function (id) {
      var card = entry.lineCards[id];
      var line = byText[card.text];
      if (!line) return;
      card.moment = msg.cards.moments[line.moment];
      card.turns = line.turns;
    });
    var asked = null;
    Object.keys(entry.lineCards).forEach(function (id) {
      if (entry.lineCards[id].text === request.text) asked = entry.lineCards[id];
    });
    if (!asked) return;
    if (!asked.moment) asked.missing = true;
    if (openLineCard && openLineCard.card === asked) redrawOpenLineCard();
  }

  // Closes `model`'s open card until its marks come back (`setLineMarks`).
  function setLineCardAside(model) {
    if (!openLineCard || openLineCard.model !== model) return;
    var range = model.getDecorationRange(openLineCard.id);
    var active = document.activeElement;
    lineCardAgain = {
      model: model, line: range ? range.startLineNumber : openLineCard.line, text: openLineCard.card.text, whole: openLineCard.whole,
      focused: !!active && !!active.closest(".nirux-line-card-zone"), caret: lineCardCaret(active)
    };
    closeLineCard();
  }

  // The card of a line of the current file, while that line is still there.
  function lineCardAt(line) {
    var entry = currentPath && models[currentPath];
    if (!entry || !entry.lineCards || !line) return null;
    var found = null;
    entry.model.getLineDecorations(line).forEach(function (decoration) {
      var card = entry.lineCards[decoration.id];
      if (card && decoration.range.startLineNumber === line && !decoration.range.isEmpty()) found = card;
    });
    return found;
  }

  function updateLineCardKey() {
    var position = editor.getPosition();
    lineCardKey.set(!!position && !!lineCardAt(position.lineNumber));
  }

  // 0: none.
  function hoverLineCard(line) {
    var model = editor.getModel();
    if (lineCardHover.model === model && lineCardHover.line === line) return;
    if (lineCardHover.model && !lineCardHover.model.isDisposed()) lineCardHover.model.deltaDecorations(lineCardHover.ids, []);
    lineCardHover = { model: model, line: line, ids: [] };
    if (!line || !model) return;
    lineCardHover.ids = model.deltaDecorations([], [{
      range: new monaco.Range(line, 1, line, 1),
      options: { isWholeLine: true, linesDecorationsClassName: "nirux-line-card-mark" }
    }]);
  }

  function closeLineCard() {
    if (!openLineCard) return;
    var zone = openLineCard.zone;
    openLineCard = null;
    lineCardOpenKey.set(false);
    editor.changeViewZones(function (zones) { zones.removeZone(zone); });
  }

  function toggleLineCard(line) {
    var card = lineCardAt(line);
    var wasOpen = !!openLineCard && openLineCard.card === card;
    closeLineCard();
    if (card && !wasOpen) showLineCard(card, line, false);
  }

  // `whole`: the quote unclamped.
  function showLineCard(card, line, whole) {
    lineCardAgain = null;
    if (!card.moment && !card.missing) requestLineCard(card);
    var layout = editor.getLayoutInfo();
    var node = lineCardNode(card, editor.getModel().getLineContent(line), whole, function () {
      closeLineCard();
      showLineCard(card, line, true);
    });
    node.style.width = Math.max(240, layout.contentWidth - layout.verticalScrollbarWidth - 24) + "px";
    var zone = document.createElement("div");
    zone.className = "nirux-line-card-zone";
    zone.appendChild(node);
    // Monaco's own handling of a click would move the caret out of the card.
    ["pointerdown", "mousedown"].forEach(function (type) {
      zone.addEventListener(type, function (event) { event.stopPropagation(); });
    });
    zone.style.visibility = "hidden";
    document.body.appendChild(zone);
    var height = zone.offsetHeight;
    document.body.removeChild(zone);
    zone.style.visibility = "";
    editor.changeViewZones(function (zones) {
      openLineCard = {
        card: card, id: card.id, line: line, model: editor.getModel(), whole: whole, width: layout.contentWidth,
        zone: zones.addZone({ afterLineNumber: line, heightInPx: height, domNode: zone })
      };
    });
    lineCardOpenKey.set(true);
  }

  function lineCardNode(card, text, whole, showWhole) {
    var moment = card.moment;
    var node = document.createElement("div");
    node.className = "nirux-line-card";
    var head = node.appendChild(document.createElement("div"));
    head.className = "nirux-line-card-head";
    head.appendChild(document.createElement("span")).textContent = "✻";
    function close() {
      var button = head.appendChild(document.createElement("button"));
      button.className = "nirux-line-card-close";
      button.textContent = "×";
      button.setAttribute("aria-label", "Close");
      button.addEventListener("click", closeLineCard);
    }
    if (!moment) {
      var state = head.appendChild(document.createElement("span"));
      state.textContent = card.missing
        ? "No conversation of this space shows an agent writing this line."
        : "Reading the conversation…";
      close();
      return node;
    }
    var task = head.appendChild(document.createElement("span"));
    task.className = "nirux-line-card-task";
    task.textContent = moment.task || "An agent";
    if (moment.time) {
      head.appendChild(document.createElement("span")).textContent =
        new Date(moment.time * 1000).toLocaleString(undefined, { dateStyle: "medium", timeStyle: "short" });
    }
    if (moment.pullRequest) {
      var pullRequest = head.appendChild(document.createElement(moment.pullRequestURL ? "a" : "span"));
      pullRequest.textContent = "#" + moment.pullRequest;
      if (moment.pullRequestURL) pullRequest.addEventListener("click", function () { openLink(moment.pullRequestURL); });
    }
    close();

    var quote = node.appendChild(document.createElement("div"));
    quote.className = "nirux-line-card-quote" + (moment.quoteIsThinking ? " thinking" : "") + (whole ? "" : " clamped");
    if (moment.quote) {
      quote.textContent = moment.quote;
      quote.addEventListener("click", function () { if (quote.scrollHeight > quote.clientHeight) showWhole(); });
    } else {
      quote.className = "nirux-line-card-note";
      quote.textContent = "No words from the agent before this edit.";
    }
    function note(words) {
      var line = node.appendChild(document.createElement("div"));
      line.className = "nirux-line-card-note";
      line.textContent = words;
    }
    if (card.turns > 1) note("Written at " + card.turns + " moments; this is the first.");
    if (text !== card.text) note("You changed this line after the agent wrote it (not saved yet).");
    node.appendChild(lineAuthorNode(card));
    return node;
  }

  // "Ask the author": one card's question, from typing it to the answer.
  function lineAuthorKey(card) {
    if (!card.moment) return null;
    return currentPath + "\n" + card.moment.messageID + "\n" + card.text;
  }

  function lineAuthorNode(card) {
    var key = lineAuthorKey(card);
    var ask = lineAuthorAsks[key] || (lineAuthorAsks[key] = {});
    var box = document.createElement("div");
    box.className = "nirux-line-card-ask";
    function line(className, text) {
      var element = box.appendChild(document.createElement("div"));
      element.className = className;
      element.textContent = text;
      return element;
    }
    function button(title, action) {
      var element = buttons.appendChild(document.createElement("button"));
      element.textContent = title;
      element.addEventListener("click", action);
      return element;
    }
    if (ask.phase) line("nirux-line-card-question", ask.question);
    var buttons = document.createElement("div");
    buttons.className = "nirux-line-card-buttons";
    switch (ask.phase) {
      case "costing":
        line("nirux-line-card-note", "Reading the conversation…");
        return box;
      case "cost":
        var cost = ask.cost;
        var size = cost.tokens ? " (about " + cost.tokens.toLocaleString() + " tokens)" : "";
        var first = cost.firstRequestUSD || [0, 0];
        line("nirux-line-card-note", "Asking sends this conversation, up to the moment it wrote this line" + size
          + ", and your question to Claude, as " + cost.account + ". A copy of the agent answers: it can read the code, "
          + "not change it, and isn’t saved. " + (cost.billed
            ? "Billed per call: the first request alone, the whole conversation, costs about $" + first[0].toFixed(2)
              + " to $" + first[1].toFixed(2) + " at API prices; the answer stops after the request that passes $" + cost.budgetUSD + "."
            : "The whole conversation counts toward your plan’s usage limits."));
        box.appendChild(buttons);
        button("Cancel", function () { setLineAuthor(card, ask.before); }).className = "nirux-line-card-cancel";
        button("Ask", function () {
          setLineAuthor(card, { phase: "asking", question: ask.question });
          postToSwift(Object.assign(lineAuthorRequest(card, "lineAuthorAsk", ask.question), { billed: cost.billed }));
        }).className = "nirux-line-card-primary";
        return box;
      case "asking":
        line("nirux-line-card-note", "The agent is answering…");
        box.appendChild(buttons);
        button("Stop", function () { postToSwift({ type: "lineAuthorStop", key: key }); });
        return box;
      case "answer":
        line("nirux-line-card-answer", ask.answer);
        if (ask.costUSD >= 0.01) line("nirux-line-card-note", "$" + ask.costUSD.toFixed(2) + " at API prices.");
        break;
      case "failed":
        line("nirux-line-card-note", ask.message);
        break;
      case "cancelled":
        line("nirux-line-card-note", "Stopped.");
        break;
    }
    var input = box.appendChild(document.createElement("input"));
    input.type = "text";
    input.className = "nirux-line-card-input";
    input.placeholder = ask.phase ? "Ask something else…" : "Ask the agent about this line…";
    input.value = ask.draft || "";
    input.addEventListener("input", function () { ask.draft = input.value; });
    input.setAttribute("aria-label", "Ask the agent about this line");
    // Typing here is the card's, not Monaco's.
    input.addEventListener("keydown", function (event) {
      event.stopPropagation();
      if (event.key === "Escape") {
        closeLineCard();
        editor.focus();
        return;
      }
      var question = input.value.trim();
      if (event.key !== "Enter" || event.isComposing || !question) return;
      event.preventDefault();
      setLineAuthor(card, { phase: "costing", question: question, before: ask });
      postToSwift(lineAuthorRequest(card, "lineAuthorCost", question));
    });
    return box;
  }

  function lineAuthorRequest(card, type, question) {
    var open = openLineCard && openLineCard.card === card ? openLineCard : null;
    var range = open && open.model.getDecorationRange(card.id);
    return {
      type: type, key: lineAuthorKey(card), path: currentPath, line: range ? range.startLineNumber : (open ? open.line : 0),
      text: card.text, sessionID: card.moment.sessionID, messageID: card.moment.messageID, question: question
    };
  }

  function setLineAuthor(card, state) {
    var key = lineAuthorKey(card);
    lineAuthorAsks[key] = state;
    redrawLineCard(key);
  }

  function receiveLineAuthor(msg) {
    var ask = lineAuthorAsks[msg.key];
    // Not for a question set aside since (Cancel).
    var awaited = { cost: ["costing"], failed: ["costing", "asking"], answer: ["asking"], cancelled: ["asking"] }[msg.phase];
    if (!ask || !awaited || awaited.indexOf(ask.phase) < 0) return;
    if (msg.phase === "cost") Object.assign(ask, { phase: "cost", cost: msg });
    else if (msg.phase === "answer") Object.assign(ask, { phase: "answer", answer: msg.text, costUSD: msg.cost });
    else if (msg.phase === "failed") Object.assign(ask, { phase: "failed", message: msg.message });
    else if (msg.phase === "cancelled") ask.phase = "cancelled";
    redrawLineCard(msg.key);
  }

  function redrawLineCard(key) {
    if (openLineCard && lineAuthorKey(openLineCard.card) === key) redrawOpenLineCard();
  }

  function redrawOpenLineCard() {
    var open = openLineCard;
    var range = open.model.getDecorationRange(open.id);
    var active = document.activeElement;
    var inCard = !active || active === document.body || !!active.closest(".nirux-line-card-zone");
    var caret = lineCardCaret(active);
    closeLineCard();
    showLineCard(open.card, range ? range.startLineNumber : open.line, open.whole);
    // Focus stays where the user moved it while the card was read or the
    // agent answered.
    if (inCard) focusLineCard(caret);
  }

  // `caret`: [start, end] in the question being typed, kept through a redraw.
  function focusLineCard(caret) {
    // A new zone shows at Monaco's next render: render now to focus in it.
    editor.render();
    // Never Ask: a second Return would send before the cost is read.
    var next = document.querySelector(".nirux-line-card-input, .nirux-line-card-cancel");
    if (!next) return;
    next.focus();
    if (caret && next.setSelectionRange) next.setSelectionRange(caret[0], caret[1]);
  }

  function lineCardCaret(element) {
    return element && element.classList && element.classList.contains("nirux-line-card-input")
      ? [element.selectionStart, element.selectionEnd] : null;
  }

  function bindLineCards(target) {
    lineCardKey = target.createContextKey("niruxLineCard", false);
    lineCardOpenKey = target.createContextKey("niruxLineCardOpen", false);
    target.onDidChangeCursorPosition(updateLineCardKey);
    target.onDidChangeModel(updateLineCardKey);
    target.addAction({
      id: "nirux.whyThisLine",
      label: "Why This Line?",
      precondition: "niruxLineCard",
      contextMenuGroupId: "navigation",
      contextMenuOrder: 0,
      run: function () { toggleLineCard(target.getPosition().lineNumber); }
    });
    target.onMouseMove(function (event) {
      var position = event.target.position;
      hoverLineCard(position && lineCardAt(position.lineNumber) ? position.lineNumber : 0);
    });
    target.onMouseLeave(function () { hoverLineCard(0); });
    // ✻ is in the line-decorations margin: line numbers keep their clicks.
    // A press on it only shows the card, caught on its way down: Monaco
    // would also fold a region that starts on its line.
    ["pointerdown", "mousedown"].forEach(function (type) {
      target.getContainerDomNode().addEventListener(type, function (event) {
        var mark = event.target;
        if (event.button !== 0 || !mark.classList || !mark.classList.contains("nirux-line-card-mark")) return;
        event.preventDefault();
        event.stopPropagation();
        if (type !== "pointerdown") return;
        toggleLineCard(lineCardHover.line);
        target.focus();
      }, true);
    });
    // Esc closes the card after Monaco's widgets and the selection took
    // theirs, before the page sends the front editor back.
    target.addCommand(monaco.KeyCode.Escape, closeLineCard, "niruxLineCardOpen && !suggestWidgetVisible && !findWidgetVisible"
      + " && !inlineSuggestionVisible && !parameterHintsVisible && !renameInputVisible && !codeActionMenuVisible"
      + " && !inSnippetMode && !editorHoverVisible && !referenceSearchVisible && !markersNavigationVisible"
      + " && !editorHasSelection && !editorHasMultipleSelections");
    // A card is as wide as the editor was: a resize lays it out again.
    target.onDidLayoutChange(function (layout) {
      if (openLineCard && openLineCard.width !== layout.contentWidth) redrawOpenLineCard();
    });
    window.addEventListener("keydown", function (event) {
      if (event.key !== "Escape" || event.isComposing || !openLineCard || target.hasWidgetFocus()
        || diffMode !== null || showsRendered()) return;
      closeLineCard();
      event.preventDefault();
      event.stopPropagation();
    }, true);
  }

  function handleMessage(msg) {
    switch (msg.type) {
      case "openFile": applyOpen(msg); break;
      case "lineMarks": setLineMarks(msg.path, msg.lines); break;
      case "lineCards": receiveLineCards(msg); break;
      case "lineAuthor": receiveLineAuthor(msg); break;
      case "switchTab":
        if (models[msg.path]) adoptTabFlags(models[msg.path], msg);
        switchToPath(msg.path, msg.focus, msg.viewKey);
        if ("shownRange" in msg) restoreShownRange(msg.path, msg.shownRange, msg.viewKey);
        break;
      case "keepView": keepView(msg.key, msg.group); break;
      case "forgetViews": msg.keys.forEach(forgetView); break;
      case "setRendered": setRendered(msg.path, msg.rendered, msg.find); break;
      case "closeTab": closeTab(msg.path); break;
      case "markSaved": markSaved(msg.path, msg.saveID); break;
      case "saveRefused": delete pendingSaves[msg.saveID]; break;
      case "goToLine":
        if (msg.path && currentPath !== msg.path) switchToPath(msg.path, msg.focus);
        // If the model is unknown (Swift/JS state diverged, e.g. after a
        // WebContent crash) the switch fails — bail rather than painting
        // the selection onto whatever file is currently displayed.
        if (msg.path && currentPath !== msg.path) break;
        if (typeof msg.line === "number") revealLine(msg.line, msg.column, msg.endLine, msg.focus, msg.rangeID);
        break;
      case "clearShownRange": clearShownRange(msg.path, false); break;
      case "enterDiff":
        if (msg.viewer === "monaco") {
          enterMonacoDiff(msg.path, msg.original);
        } else {
          enterPierreDiff(msg.path, msg.original);
        }
        restoreDiffPlace(msg.viewKey && keptViews[msg.viewKey]);
        break;
      case "unsavedAmong": reportUnsaved(msg.requestID, msg.paths); break;
      case "enterPierreDiff": enterPierreDiff(msg.path, msg.original); break;
      case "enterMonacoDiff": enterMonacoDiff(msg.path, msg.original); break;
      case "enterDiffGroup": enterPierreDiffGroup(msg, keptViews[msg.viewKey]); break;
      case "exitDiff": exitDiff(msg.focus); break;
      case "toggleWordWrap": toggleWordWrap(); break;
      case "saveAll": saveBuffers(msg); break;
      case "toggleMinimap": toggleMinimap(); break;
      case "getSelection": reportSelection(msg.requestID); break;
      case "moveCaretToTextEdge": moveCaretToTextEdge(msg.edge); break;
      case "takeKeyboard":
        // Opened without the keyboard, nothing has the page's focus yet.
        var focused = document.activeElement;
        if (showsRendered()) {
          if (!markdownView.contains(focused)) markdownView.focus();
        } else if ((!focused || focused === document.body) && diffMode !== "pierre" && diffMode !== "pierre-group") {
          activeEditor().focus();
        }
        break;
      case "textEdgeDestinations":
        textEdgeDestinations = { left: !!msg.left, right: !!msg.right, up: !!msg.up, down: !!msg.down };
        break;
    }
  }

  // Public API for Swift -> JS calls. Single entry point so we don't pile
  // up window.niruxBridge methods that mirror Swift state.
  window.niruxBridge = {
    handle: function (json) {
      try {
        var msg = typeof json === "string" ? JSON.parse(json) : json;
        if (!editor) {
          pendingMessages.push(msg);
        } else {
          handleMessage(msg);
        }
      } catch (e) {
        postToSwift({ type: "error", message: String(e) });
      }
    },
    // `path`'s caret, "line:column", for an editor of the user's to open
    // at; none while another tab shows, or this one reads rendered.
    caret: function (path) {
      var target = path === currentPath && !showsRendered() ? activeEditor() : null;
      var position = target && target.getPosition();
      return position ? position.lineNumber + ":" + position.column : "";
    },
    // Base64 transport — avoids embedding raw JSON (backticks, ${...}) in a
    // JS template literal, which broke on files containing those sequences.
    handleB64: function (b64) {
      try {
        var binary = atob(b64);
        var bytes = new Uint8Array(binary.length);
        for (var i = 0; i < binary.length; i++) bytes[i] = binary.charCodeAt(i);
        var json = new TextDecoder("utf-8").decode(bytes);
        window.niruxBridge.handle(json);
      } catch (e) {
        postToSwift({ type: "error", message: "b64 decode failed: " + String(e) });
      }
    },
    setTheme: function (name) {
      if (window.monaco) monaco.editor.setTheme(name);
    },
    // A tab's text, unsaved edits included; null for a tab it doesn't hold.
    text: function (path) {
      var entry = models[path];
      return entry ? entry.model.getValue() : null;
    }
  };

  require(["vs/editor/editor.main"], function () {
    monaco.editor.defineTheme("nirux-dark", {
      base: "vs-dark",
      inherit: true,
      rules: [],
      colors: {
        // Theme.Color.surface (the active tab's fill), textPrimary,
        // textDisabled and textSecondary for line numbers, accent.
        "editor.background": "#20202A",
        "editor.foreground": "#ECECF1",
        "editorLineNumber.foreground": "#4A4A56",
        "editorLineNumber.activeForeground": "#A0A0AD",
        "editor.selectionBackground": "#78A3F740",
        "editor.inactiveSelectionBackground": "#78A3F726",
        "editor.lineHighlightBackground": "#FFFFFF08",
        "editorStickyScroll.background": "#20202A",
        "editorStickyScroll.shadow": "#00000066",
        "editorStickyScrollHover.background": "#292933",
        "editorGutter.background": "#20202A",
        "editorWidget.background": "#292933",
        "editorCursor.foreground": "#78A3F7",
        "editorBracketHighlight.foreground1": "#7aa2f7",
        "editorBracketHighlight.foreground2": "#e0af68",
        "editorBracketHighlight.foreground3": "#9ece6a",
        "editorBracketHighlight.foreground4": "#bb9af7",
        "editorBracketHighlight.foreground5": "#7dcfff",
        "editorBracketHighlight.foreground6": "#f7768e",
        "editorBracketHighlight.unexpectedBracket.foreground": "#ff6b7d",
        "editorBracketPairGuide.activeBackground1": "#7aa2f766",
        "editorBracketPairGuide.activeBackground2": "#e0af6866",
        "editorBracketPairGuide.activeBackground3": "#9ece6a66",
        "editorBracketPairGuide.activeBackground4": "#bb9af766",
        "editorBracketPairGuide.activeBackground5": "#7dcfff66",
        "editorBracketPairGuide.activeBackground6": "#f7768e66",
        "diffEditor.insertedLineBackground": "#17462f80",
        "diffEditor.insertedTextBackground": "#2f8f5f80",
        "diffEditor.removedLineBackground": "#5a1f2c80",
        "diffEditor.removedTextBackground": "#b94b5e80",
        "diffEditorGutter.insertedLineBackground": "#2f8f5fcc",
        "diffEditorGutter.removedLineBackground": "#b94b5ecc",
        "diffEditorOverview.insertedForeground": "#41d487",
        "diffEditorOverview.removedForeground": "#ff6b7d",
        "diffEditor.border": "#FFFFFF1F"
      }
    });

    editor = monaco.editor.create(document.getElementById("editor"), {
      value: "",
      language: "plaintext",
      theme: "nirux-dark",
      automaticLayout: true,
      fontFamily: "ui-monospace, SF Mono, Menlo, monospace",
      fontSize: 13,
      minimap: { enabled: false },
      scrollBeyondLastLine: false,
      // A wheel the editor can't scroll goes on, to WebKit and then to the
      // strip's swipe (StripSwipe).
      scrollbar: { alwaysConsumeMouseWheel: false },
      renderLineHighlight: "all",
      smoothScrolling: true,
      stickyScroll: { enabled: true },
      bracketPairColorization: { enabled: true },
      guides: { bracketPairs: true },
      find: { seedSearchStringFromSelection: "selection" }
    });

    // Cmd+S → ask Swift to write the active file. Swift writes, then sends
    // markSaved back so JS can adopt the new clean baseline.
    editor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyS, function () {
      requestSave();
    });

    // Explicit find binding — guarantees Cmd+F opens the find widget even if
    // key routing above the WebView ever intercepts it before Monaco sees it.
    editor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyF, function () {
      editor.getAction("actions.find").run();
    });

    bindZoomCommands(editor);
    bindTextEdgeKeys(editor);
    bindLineCards(editor);

    // Explicit go-to-line binding — same rationale as the Cmd+F binding
    // above. addCommand registers page-globally, so route through
    // activeEditor(): targeting `editor` while the diff surface is up would
    // open the goto-line input on the hidden editor.
    editor.addCommand(monaco.KeyMod.WinCtrl | monaco.KeyCode.KeyG, function () {
      var target = activeEditor();
      if (target) target.getAction("editor.action.gotoLine").run();
    });

    // Cmd+P → ask Swift to show its native file picker, scoped to the workspace.
    editor.addCommand(monaco.KeyMod.CtrlCmd | monaco.KeyCode.KeyP, function () {
      postToSwift({ type: "filePickerRequest" });
    });

    // Cmd+Opt+Enter → send selection to the agent terminal. The
    // precondition keeps Monaco's own Cmd+Opt+Enter (Replace All) working
    // while the find widget is open; Swift's key interceptor forwards the
    // chord here instead of the menu for editor columns.
    editor.addCommand(
      monaco.KeyMod.CtrlCmd | monaco.KeyMod.Alt | monaco.KeyCode.Enter,
      function () { postToSwift({ type: "sendSelectionShortcut" }); },
      "!findWidgetVisible"
    );

    hideStatus();
    postToSwift({ type: "monacoReady" });

    // Drain anything Swift sent before Monaco was ready.
    var queued = pendingMessages;
    pendingMessages = [];
    for (var i = 0; i < queued.length; i++) {
      handleMessage(queued[i]);
    }
  });
})();
