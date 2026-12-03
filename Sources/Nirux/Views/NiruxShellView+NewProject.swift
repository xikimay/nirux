import AppKit

// MARK: - A project in one gesture (docs/design/spaces.md, "One door: ⌘N")

extension NiruxShellView {
    enum MadeProject: Equatable, Sendable {
        case folder(String)
        case failed(String)
        /// Its sheet closed: nothing waited for it any more.
        case stopped(String)
    }

    struct ProjectBeingMade {
        let source: NewProject.Source
        let cancellation: BoundedProcess.Cancellation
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
        let cancellation = BoundedProcess.Cancellation()
        let folder: String
        let doing: String
        let make: @Sendable () -> MadeProject
        switch source {
        case .folder(let folder):
            return pickRepository(folder, for: panel, spaceID: panel.space.id)
        case .gitHub(let link):
            folder = parent + "/" + link.folderName
            doing = "cloning \(link.ownerAndName) into \(Self.projectsFolderTitle)"
            make = { Self.clone(link, into: parent, tools: tools, cancellation: cancellation) }
        case .named(let name):
            folder = parent + "/" + name
            doing = "making \(name) in \(Self.projectsFolderTitle)"
            make = { Self.makeProject(named: name, in: parent, tools: tools) }
        }
        // Before anything is made: its space couldn't be.
        guard projectStore.availability == .writable else { return panel.pickFailed(Self.anchorsLockedMessage) }
        // Case ignored, as the disk ignores it.
        let key = folder.lowercased()
        switch projectsBeingMade[key]?.source {
        case source?:
            break  // Already under way: the sheet waits for that one.
        case let other?:
            return panel.pickFailed("\(Self.projectsFolderTitle)/\((folder as NSString).lastPathComponent) is still being made for "
                + "\(Self.title(of: other)): try again once it’s done.")
        case nil:
            projectsBeingMade[key] = ProjectBeingMade(source: source, cancellation: cancellation)
            Self.offMain(make) { [weak self] made in
                self?.projectsBeingMade[key] = nil
                self?.deliverProject(made, folder: folder)
            }
        }
        panel.awaitProject(folder, doing: doing)
    }

    /// The sheet waiting for a clone closed: nothing else waits for it.
    func stopProject(awaitedBy panel: NewTaskPanel) {
        guard let folder = panel.awaitedProject else { return }
        projectsBeingMade[folder.lowercased()]?.cancellation.cancel()
    }

    private static func title(of source: NewProject.Source) -> String {
        switch source {
        case .folder(let folder): return folder.abbreviatedPath()
        case .gitHub(let link): return link.ownerAndName
        case .named(let name): return "New Project “\(name)”"
        }
    }

    func projectReady(_ folder: String) {
        showToast("\((folder as NSString).lastPathComponent) is ready in \(Self.projectsFolderTitle)")
    }

    /// To the sheet still waiting for it, else in a toast: the user picked
    /// another repository meanwhile, started the task, or closed the sheet.
    private func deliverProject(_ made: MadeProject, folder: String) {
        guard let panel = newTaskPanel, panel.panel != nil, panel.awaitedProject == folder, !panel.isStarting, !panel.isHidden else {
            switch made {
            case .folder(let folder): return projectReady(folder)
            case .failed(let message): return showToast(message, tone: .error)
            case .stopped(let message): return showToast(message)
            }
        }
        switch made {
        case .folder(let folder): pickRepository(folder, for: panel, spaceID: panel.space.id, awaited: true)
        case .failed(let message), .stopped(let message): panel.pickFailed(message)
        }
    }

    /// Into `parent`, anonymously over https; gh, signed in to the user's
    /// account, only for what that can't read: a private repository. An
    /// existing folder is picked when it is a clone of the same repository,
    /// else left as it is; a clone that didn't finish goes to the Trash.
    nonisolated static func clone(
        _ link: NewProject.GitHubLink, into parent: String, tools: WorktreeCleanup.Tools,
        cancellation: BoundedProcess.Cancellation = .init()
    ) -> MadeProject {
        let folder = parent + "/" + link.folderName
        let shown = projectsFolderTitle + "/" + link.folderName
        if FileManager.default.fileExists(atPath: folder) {
            let origin = WorktreeCleanup.git(["remote", "get-url", "origin"], in: folder, tools: tools)
            let isClone = FileManager.default.fileExists(atPath: folder + "/.git") && origin.status == 0
                && GitHubRepository(remoteURL: origin.stdout)?.hasOwnerAndName(of: GitHubRepository(owner: link.owner, name: link.name)) == true
            return isClone ? withCommit(folder, link: link, tools: tools) : .failed("\(shown) already exists and isn’t a clone of "
                + "\(link.ownerAndName): Nirux leaves it as it is. Rename it, or pick it with Choose Repository….")
        }
        do {
            try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        } catch {
            return .failed("\(projectsFolderTitle) can’t be made: \(error.localizedDescription)")
        }
        var tools = tools
        tools.environment["GIT_TERMINAL_PROMPT"] = "0"
        func run(_ executable: String, _ arguments: [String]) -> BoundedProcess.Outcome? {
            BoundedProcess.execute(
                executableURL: URL(fileURLWithPath: executable), arguments: arguments, currentDirectoryURL: URL(fileURLWithPath: parent),
                environment: .inherited(adding: tools.runEnvironment), timeout: cloneTimeout, captureStandardError: true,
                cancellation: cancellation
            )
        }
        func failure(_ outcome: BoundedProcess.Outcome?) -> NewProject.CloneFailure {
            NewProject.CloneFailure(output: outcome.map { String(decoding: $0.standardError + $0.standardOutput, as: UTF8.self) } ?? "")
        }
        var cloned = run(tools.gitPath, ["clone", "--quiet", "--", link.cloneURL, folder])
        if let status = cloned?.terminationStatus, status != 0, failure(cloned) == .noAccess, let gh = tools.ghPath {
            tools.environment.merge(GitHub.CLI.environment) { _, neutral in neutral }
            cloned = run(gh, ["repo", "clone", link.ownerAndName, folder, "--", "--quiet"])
        }
        if cloned?.terminationStatus == 0 { return withCommit(folder, link: link, tools: tools) }
        // Not left half made (a checkout that failed, a clone stopped): the
        // next try would take it for the clone.
        let trashed = FileManager.default.fileExists(atPath: folder) && (try? tools.trash(URL(fileURLWithPath: folder))) != nil
        let partial = trashed ? " Its partial folder is in the Trash." : ""
        switch cloned?.stop {
        case .cancelled?: return .stopped("Cloning \(link.ownerAndName) stopped." + partial)
        case .timedOut?: return .failed("Cloning \(link.ownerAndName) took over \(Int(cloneTimeout / 60)) minutes: stopped." + partial)
        case _ where cloned == nil: return .failed("git couldn’t start to clone \(link.ownerAndName)." + partial)
        default: return .failed(failure(cloned).message(cloning: link, hasGitHubCLI: tools.ghPath != nil) + partial)
        }
    }

    /// The clone, once it has a commit a task can branch from: not an empty
    /// repository, nor a clone stopped midway.
    private nonisolated static func withCommit(_ folder: String, link: NewProject.GitHubLink, tools: WorktreeCleanup.Tools) -> MadeProject {
        guard WorktreeCleanup.git(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: folder, tools: tools).status != 0 else {
            return .folder(folder)
        }
        return .failed("\(link.ownerAndName) has no commit in \(projectsFolderTitle)/\(link.folderName) yet, and a task branches from one: "
            + "commit or pull there, then pick it with Choose Repository….")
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
                let reason = NewProject.lastError(in: result.stderr)
                return .failed("git \(step[0]) failed in \(shown)\(trashed ? ", now in the Trash" : ""): "
                    + (reason.isEmpty ? "status \(result.status)" : reason))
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
