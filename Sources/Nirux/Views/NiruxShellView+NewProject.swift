import AppKit

// MARK: - A project in one gesture (docs/design/spaces.md, "One door: ⌘N")

extension NiruxShellView {
    enum MadeProject: Equatable, Sendable {
        case folder(String)
        case failed(String)
    }

    /// Past it a clone stops, and its partial folder goes to the Trash.
    nonisolated static let cloneTimeout: TimeInterval = 30 * 60
    nonisolated static let projectsFolderTitle = "~/" + NewProject.parentFolderName

    /// The ⌘N sheet on `source`'s project, cloned or made first: its first
    /// task's space is born from it.
    func newTask(in source: NewProject.Source) {
        guard let panel = showNewPanel() ?? newTaskPanel.flatMap({ $0.isHidden ? nil : $0 }) else { return }
        pickProject(source, for: panel)
    }

    /// "Clone from GitHub…".
    func askGitHubLink(for panel: NewTaskPanel) {
        guard let typed = askLine(
            "Clone from GitHub", detail: "Paste a link to a GitHub repository: it’s cloned into \(Self.projectsFolderTitle).",
            placeholder: "https://github.com/owner/repository", confirm: "Clone"
        ) else { return }
        guard let link = NewProject.GitHubLink(typed) else {
            return panel.pickFailed("“\(typed.trimmingCharacters(in: .whitespacesAndNewlines))” isn’t a link to a GitHub repository.")
        }
        pickProject(.gitHub(link), for: panel)
    }

    /// "New Project…".
    func askProjectName(for panel: NewTaskPanel) {
        guard let typed = askLine(
            "New Project", detail: "A new folder in \(Self.projectsFolderTitle), with git.", placeholder: "Name", confirm: "Create"
        ) else { return }
        guard let name = NewProject.folderName(typed) else {
            return panel.pickFailed("A project’s name names its folder: not empty, no “/” or “:”, not starting with “.”.")
        }
        pickProject(.named(name), for: panel)
    }

    /// Clones or makes `source`'s project off the main thread, one at a
    /// time per folder, then selects its repository in the sheet.
    func pickProject(_ source: NewProject.Source, for panel: NewTaskPanel) {
        let parent = sideEffects.homeDirectory() + "/" + NewProject.parentFolderName
        let tools = worktreeCleanupTools()
        let folder: String
        let make: @Sendable () -> MadeProject
        switch source {
        case .folder(let folder):
            return pickRepository(folder, for: panel, spaceID: panel.space.id)
        case .gitHub(let link):
            folder = parent + "/" + link.name
            panel.awaitProject(folder, saying: "Cloning \(link.ownerAndName) into \(Self.projectsFolderTitle)…")
            make = { Self.clone(link, into: parent, tools: tools) }
        case .named(let name):
            folder = parent + "/" + name
            panel.awaitProject(folder, saying: "Making \(name) in \(Self.projectsFolderTitle)…")
            make = { Self.makeProject(named: name, in: parent, tools: tools) }
        }
        // Already under way: the sheet waits for that one.
        guard projectsBeingMade.insert(folder).inserted else { return }
        Self.offMain(make) { [weak self] made in
            self?.projectsBeingMade.remove(folder)
            self?.deliverProject(made, folder: folder)
        }
    }

    /// To the sheet still waiting for it, else in a toast: the user picked
    /// another repository meanwhile, started the task, or closed the sheet.
    private func deliverProject(_ made: MadeProject, folder: String) {
        guard let panel = newTaskPanel, panel.awaitedProject == folder, !panel.isStarting, !panel.isHidden else {
            switch made {
            case .folder(let folder): return showToast("\((folder as NSString).lastPathComponent) is ready in \(Self.projectsFolderTitle)")
            case .failed(let message): return showToast(message, tone: .error)
            }
        }
        switch made {
        case .folder(let folder): pickRepository(folder, for: panel, spaceID: panel.space.id)
        case .failed(let message): panel.pickFailed(message)
        }
    }

    /// Into `parent`, anonymously over https; gh, signed in to the user's
    /// account, only for what that can't read: a private repository. An
    /// existing folder is picked when it is a clone of the same repository,
    /// else left as it is.
    nonisolated static func clone(_ link: NewProject.GitHubLink, into parent: String, tools: WorktreeCleanup.Tools) -> MadeProject {
        let folder = parent + "/" + link.name
        let shown = projectsFolderTitle + "/" + link.name
        if FileManager.default.fileExists(atPath: folder) {
            let origin = WorktreeCleanup.git(["remote", "get-url", "origin"], in: folder, tools: tools)
            // A commit checked out: not a clone stopped midway.
            let isClone = FileManager.default.fileExists(atPath: folder + "/.git") && origin.status == 0
                && GitHubRepository(remoteURL: origin.stdout)?.hasOwnerAndName(of: GitHubRepository(owner: link.owner, name: link.name)) == true
                && WorktreeCleanup.git(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: folder, tools: tools).status == 0
            return isClone ? .folder(folder) : .failed("\(shown) already exists and isn’t a clone of \(link.ownerAndName): "
                + "Nirux leaves it as it is. Rename it, or pick it with Choose Repository….")
        }
        do {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        } catch {
            return .failed("\(projectsFolderTitle) can’t be made: \(error.localizedDescription)")
        }
        var tools = tools
        tools.environment["GIT_TERMINAL_PROMPT"] = "0"
        var cloned = WorktreeCleanup.git(["clone", "--quiet", "--", link.cloneURL, folder], in: parent, tools: tools, timeout: cloneTimeout)
        var failure = NewProject.CloneFailure(output: cloned.stderr)
        if cloned.status != 0, cloned.status != -1, failure == .noAccess, let gh = tools.ghPath {
            tools.environment.merge(GitHub.CLI.environment) { _, neutral in neutral }
            cloned = WorktreeCleanup.run(
                executable: gh, arguments: ["repo", "clone", link.ownerAndName, folder, "--", "--quiet"], in: parent, tools: tools,
                timeout: cloneTimeout
            )
            failure = NewProject.CloneFailure(output: cloned.stderr + cloned.stdout)
        }
        switch cloned.status {
        case 0:
            return .folder(folder)
        case -1:
            let trashed = FileManager.default.fileExists(atPath: folder) && (try? tools.trash(URL(fileURLWithPath: folder))) != nil
            return .failed("Cloning \(link.ownerAndName) didn’t start, or took over \(Int(cloneTimeout / 60)) minutes"
                + (trashed ? ": its partial folder is in the Trash." : "."))
        default:
            return .failed(failure.message(cloning: link, hasGitHubCLI: tools.ghPath != nil))
        }
    }

    /// A new folder in `parent`, never one that exists, with git and an
    /// empty first commit: a task branches from a commit. Trashed if git
    /// fails, so the same name can be tried again.
    nonisolated static func makeProject(named name: String, in parent: String, tools: WorktreeCleanup.Tools) -> MadeProject {
        let folder = parent + "/" + name
        let shown = projectsFolderTitle + "/" + name
        guard !FileManager.default.fileExists(atPath: folder) else {
            return .failed("\(shown) already exists: pick another name, or pick it with Choose Repository….")
        }
        do {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: false)
        } catch {
            return .failed("\(shown) can’t be made: \(error.localizedDescription)")
        }
        let configured = WorktreeCleanup.git(["config", "--get", "init.defaultBranch"], in: folder, tools: tools).status == 0
        for step in [["init", "--quiet"] + (configured ? [] : ["-b", "main"]), ["commit", "--quiet", "--allow-empty", "-m", "Initial commit"]] {
            let result = WorktreeCleanup.git(step, in: folder, tools: tools)
            guard result.status == 0 else {
                let trashed = (try? tools.trash(URL(fileURLWithPath: folder))) != nil
                return .failed("git \(step[0]) failed in \(shown)\(trashed ? ", now in the Trash" : ""): "
                    + NewProject.lastError(in: result.stderr))
            }
        }
        return .folder(folder)
    }

    /// One line typed in an alert; nil when cancelled.
    private func askLine(_ title: String, detail: String, placeholder: String, confirm: String) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = placeholder
        alert.accessoryView = field
        alert.addButton(withTitle: confirm)
        alert.addButton(withTitle: "Cancel")
        // Once the alert shows: before, its window can't take the focus.
        DispatchQueue.main.async { [weak field] in field?.window?.makeFirstResponder(field) }
        return sideEffects.runModal(alert) == .alertFirstButtonReturn ? field.stringValue : nil
    }
}
