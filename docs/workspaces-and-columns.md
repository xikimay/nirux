# Workspaces and columns

Every shortcut mentioned here is also listed in [Keyboard shortcuts](keyboard-shortcuts.md).

## The sidebar

Each workspace is a row: its title and time, then one sentence that says where it stands. At rest, with nothing going on, the row is its title alone. Before the title, its state icon, the same one the folded rail, the command bar and the requests show: an amber disc while an agent waits for you (a command or a question), a red "!" for an error, a green ring while an agent works, a grey check once a turn has ended, a grey ring while its pull request's checks run (an arc that turns while the window is in sight, dashes with Reduce motion or on an archived task), a green ring with a check once they pass, a violet disc once merged, a struck grey ring for a blocker, a grey "?" while the agent asks the one that started it, a small grey dot at rest. Two grounds stand out: amber, the task waits for you, with what it asks and the buttons that answer; light, the workspace on screen. Under the space's name, **Board** opens the space's Board, and reads open (its symbol in blue) while the Board's column is on screen; at the bottom, **History** opens `Session History…`. Each shows once it has something: Board once the space has a task or its Lead, History once the space has a session. The sentence is the first of these that applies (the table below).

The space's name stays at the top while the rows scroll: a click lists the spaces, and its tooltip says what the space used over the last 7 days. At its right, `2 need you` counts the agents that wait for your answer, in every space: a click lists them, and a click on one brings its agent up, or opens [the card](spaces-and-tasks.md#the-lead) your Lead asks you to answer. What else needs you says so on its row alone: a step of yours, a held wake, an agent's wish to ask another. Once the row of the workspace on screen is out of sight, a button with its title shows at the end of the list where it went: a click brings the row back.

| Sentence | When |
| --- | --- |
| `Needs you · claude wants to run` (amber) | an agent is waiting for you, here for the command under it |
| `Asking <parent>` | the agent is waiting for an answer from the agent that started it ([Mission handoffs](missions.md)) |
| `Working · #39`, `Write the page · 4/5` | an agent is working, with its pull request or its step in the day plan |
| `Checks failed · #39` (red) | the checks of its [pull request](pull-requests.md) failed, and no agent is working |
| `Paused` | its agent hasn't resumed since Nirux started |
| `Blocked · waits for #212` | the blocker noted in the workspace's context |
| **Budget** or `Over budget` | the task spent its space's week budget |
| `Waits for its checks · #39`, `Waits for Nightly` | its agent ended its turn, and Nirux wakes it when its checks, or that GitHub Actions run, end |
| `Ready to merge · #39`, `Checks running · #39` | the state of its pull request |
| `Done · fix pushed, CI green` | where the last Claude Code turn left the task, in about 20 characters, with **Show a one-line status per task** on (Settings › Notifications) |

A sentence with no room for all its words ends after a whole word, then `…`: point at it to read the rest. What stops a task (it waits for you, an error, a blocker) takes up to three lines first. Point at a title for the rest: the goal, the branch, the next step, the last status.

The row of the workspace on screen says it all: its whole title and sentence, its goal, its columns when it has several, its changes, its pull request's links and its product task, its steps, its next step and its branch.

An amber **Budget** menu beside a task’s title shows its usage, limit and choices. Press Return or Space on the button to open it. **Fresh start** is available only while the agents are at rest. If another decision needs your attention, the row can combine the choices under **Choose…**.

At the right of the sentence is the one button for what stays stopped until you choose: **Resume** after an API error, **Interrupt** for a silent turn, **Type it now** for a message that waits, **Review** on the Lead's row. When there are several choices, or a long one, it reads **Choose…** and opens them as a menu, each with why it is offered: past the space's budget, what the task used, the limit, and what **Continue** and **Fresh start** do. What can wait shows as a blue link there while the pointer is over the row: **See check**, **Clean up**, **Resume**, **See changes**. A row that waits for you has its answers under the request instead.

A row's `⋯` menu, or a right click, has all of these too, then:

- `Rename Workspace` changes the title. A double-click on the row does too.
- `Edit Context…` holds notes on the work: purpose, phase, latest summary, next step, blocker. They are saved with the workspace.
- `Organize › Archive` puts a finished workspace away. Archived workspaces wait behind the **Archived** row near the bottom of the sidebar, above History, and don't poll GitHub.

`Ctrl+Cmd+S` folds the sidebar into a rail of icons: the space's Lead, then one state icon per task with the task's initials in its ring, ringed in amber only when an agent is waiting for you (the reason then takes the place of the initials, as an error's "!" does), and a working one breathes. Hover an icon for its name and what its row says. A click goes where a click on its row goes (a task whose agent waits for you opens on that agent), and a right-click opens the task's menu; drag and double-click to rename stay in the unfolded sidebar. Under the rail: the archived tasks (unfolds the sidebar with the Archived list open), a new task, and the Board. The sidebar also folds by itself when the window is narrower than 900 points, and unfolds again from 940 points if you had it unfolded.

## Columns

A workspace's columns sit side by side. `Cmd+T` adds a terminal, `Cmd+B` a browser, and `Open Editor` in the command palette an editor. Drag an edge of the column you work in to resize it: in the middle of the window it grows on both sides and its two neighbours give way alike; elsewhere the neighbour across that edge does. It stops at a third, a half and two thirds of the window, and a double-click sets it back to half. `Cmd+E` steps through preset widths. When the columns don't fit in the window, the one you work in comes to the middle; at either end of the row, the row stops at the window's edge. Drag a column by its header to move it along the row, as `Shift+Cmd+Left` and `Shift+Cmd+Right` do: it lifts, the others make room as it passes, and it lands where you let go. Hold it near the left or right edge and the row scrolls to the columns out of view. `Esc`, or letting go outside the columns, puts it back. The window moves from its title bar, not from a column's header.

On a trackpad, two fingers moving sideways over the columns slide the row. It follows your fingers, stretches at either end, and settles on the column your fingers' speed carries it to, which becomes the one you work in. What lies under your fingers scrolls first: a long line in the editor, a wide page or table, the browser's back and forward, a terminal program that uses the mouse (vim, tmux). Only a scroll it can't take moves the row. The row slides only while System Settings › Trackpad › More Gestures › Swipe between pages scrolls with two fingers. Double-tapping with two fingers (Smart zoom, in Scroll & Zoom) fits the column under them to the window, and a second double tap sets it back.

### Terminals

Terminals are drawn by Ghostty's engine and follow the appearance settings of your [Ghostty configuration](terminal-appearance.md).

- `Cmd+F` searches the scrollback and highlights every match.
- `Cmd+click` on a web URL opens it as a browser column in the same workspace. File links open in the editor (or in your own, see below), and other schemes go to their macOS handler.
- When a shell exits, press Enter to restart it. The scrollback is kept.

### Editor

The editor opens files in tabs, with a file tree, a search across the workspace, the list of git changes and a diff view for each file (`Shift+Cmd+D`). Diffs read as in Branch Review, unified and one file after another: a file's own diff under its tab, and Uncommitted Changes, a branch's or a checkpoint's files each under a row that folds it. `Cmd+S` never writes over a file that changed on disk: the editor says so, and Compare, Take Disk or Keep Mine settles it. Closing a tab, the column, the workspace or Nirux with unsaved changes asks to save them first. `Option+Cmd+Return` sends the selection to the agent's terminal.

#### The front editor

What an agent shows, a terminal's file link, a search result, the palette's Open Editor and a diff of the changes open in the front editor: a full editor column that comes to the centre in front of the row. The row stays where it was and dims behind it, sharp. Opened by an agent, it leaves the keyboard where you were typing, and while you type it waits behind a pill at the top of the row ("README.md ⌘Y") instead of coming up over you. For a task that isn't on screen, the view stays where it is and the tooltip of the task's row in the sidebar names the file: a click on the row brings the front editor up. Opened by you, it takes the keyboard. `Cmd+Y`, `Esc` in it (when no find field, suggestion or selection takes it) or a click on the row sends it back as it is, its history, scroll and selection kept, and `Cmd+Y` brings it up again, so you can switch between it and your terminals. A click on the row gives the column you clicked the keyboard. A double-click on its header, or Keep in Row in its ⋯ menu, puts it in the row after the column it came from, with what it shows and anything unsaved as its tabs; the same on an editor of the row (Bring to Centre) brings that one up as the front editor, its tabs becoming its history. It isn't restored at launch, even one brought up from the row, nor is its history: keep it in the row to find it again.

The front editor has no tabs: it keeps the last ten things it showed in the task (files, lines shown, drafts, diffs), more while some hold unsaved edits or after Bring to Centre brought more tabs, until the next thing shown. Each comes back as it was on screen: rendered or source, its diff, scrolled and selected where you left it, its lines highlighted where edits above them moved them. ‹ and › in its header, or `Ctrl+-` and `Ctrl+Shift+-` while it has the keyboard, go back and forward through them (in a terminal, `Ctrl+-` stays the shell's undo), and its ⋯ menu lists them, the latest first. Something new shown while you are back drops the ones ahead, as in a browser, except one with unsaved edits, which stays until you save or discard it; the header says Unsaved. `Cmd+W` takes out the one on screen and shows the one before it; its file closes once nothing else in the history shows it, asking first about unsaved edits. An editor column restored in the row keeps opening files itself while you work in it.

The editor's ⋯ menu opens the file at the caret in Zed, Cursor or VS Code, whichever are installed (with unsaved edits, Save and Open saves it first), and Reveal in Finder shows it. **Settings › General › Open files in** sends a file link you `Cmd+click` in a terminal to one of them instead, at its line; the command palette then also offers `Open in Zed` (or Cursor, VS Code) for the workspace's folder. Everything else, `Open Editor` included, opens in Nirux's editor.

**Why this line?** Hovering a line an agent of the space may have written puts ✻ just after its number. A click on ✻, or Why This Line? in the editor's context menu, opens a card under the line: the task, when the agent wrote it, its pull request, and the agent's own last words before that edit, quoted as they were (its thinking in italics). The marks come from git blame and the space's sessions; the card reads the conversations of the sessions at work when the line was committed, Claude's transcript or the copy Nirux keeps of it ([Conversations Nirux keeps](spaces-and-tasks.md#conversations-nirux-keeps)), only when you open it: no model is called and nothing leaves the Mac. A line you changed and haven't saved says so; a line no conversation shows an agent writing says that instead. `Esc` or × closes the card.

The card can also ask the agent: type a question under its words and press Return. Nirux first says what asking sends (the conversation up to that moment, about how many tokens, and your question, to Claude under the account `claude` uses) and waits for **Ask**. A copy of the agent as it was then answers in the card: it can read the code, not change it, and isn't saved. **Stop** ends it; it stops by itself after 6 minutes, or once it passes $3 at API prices. It works for a conversation Claude has deleted too, from the copy Nirux keeps.

Lines an agent shows are highlighted, with a few lines above them in view, and the header names them ("Lines 40–52") until you edit them or the file opens again. A Markdown file opened in the front editor reads rendered, unless it opens at a line; one opened in an editor of the row shows its source. The toggle beside the diff button switches the tab, and `Cmd+F` shows the source with its find. A draft an agent wrote for you to paste (the `nirux-draft` skill) shows as text, wrapped, with Copy Draft in the header; its diff stays side by side, following Toggle Word Wrap.

### Browser

A browser column keeps its URL history, downloads files to `~/Downloads`, and opens the Web Inspector with `Option+Cmd+I`. `Cmd+F` finds text in the page and counts the matches.

`Import Browser Cookies` in the command palette copies the cookies of a Chrome, Brave, Arc or Edge profile, so that pages open signed in. The action is listed when one of these browsers is found.

## Finding your way

- `Cmd+P` opens the command palette (`Shift+Cmd+P` from the editor). It lists the current space's workspaces and its five most recent sessions, then the actions. Type a workspace's name, branch, space or folder and press Return to go to it, in any space, archived ones included. Each row shows its agents' state.
- `Cmd+J` goes to the agent that has waited for you longest, those you have not seen yet first. With the sidebar folded, it opens the requests under the command bar instead: each with its answers (Allow, Yes, Reply…); press `Cmd+J` again to go to the one chosen (`↑` `↓` choose). A click on an amber icon of the rail shows its task's request beside it.
- `Session History…` (command palette, Space menu, once the space has a session) lists every past Claude Code and Codex session of the space, including those whose worktree was cleaned up. Return resumes one, in its workspace or in a new one, and brings its worktree back if needed.
- `Option+Cmd+F`, Search Everywhere, finds text in the scrollback of every terminal, in every workspace and space, then in the transcripts of your Claude sessions. Picking a terminal match opens that terminal's find bar on it. Picking a transcript match resumes the session or goes to its column.
- `Shift+Cmd+F` searches the files of the current workspace.

The command bar sits at the top of the window, level with its buttons. It shows the space (click for the space menu), the task on screen and where it stands (click for the task's menu), the search (`Cmd+P`, which opens under the bar), and how many requests wait for you in every space (click or `Cmd+J`: the requests with the sidebar folded, the next agent with it unfolded). New is in the sidebar and `Cmd+N` (and a click on the task part when nothing is open), the [Board](pull-requests.md#the-board) is `Ctrl+Cmd+B`, in the Space menu and in the command palette once the space's team has a task or its Lead.

## After a restart

Nirux saves the layout of every workspace, its editor tabs, its browser URLs and the sidebar's state, and restores them at launch. Agents come back too, as [Agent status](agent-status.md#after-a-restart) explains.
