import AppKit
import NiruxCore

// MARK: - First tasks from scratch (plans 9 and 10 of "Nirux, the essentials")

extension NiruxShellView {
    /// A repository the first-run screen picked, as ⌘N would start in it.
    struct FirstProject {
        let repository: NewTaskPanel.Repository
        let target: NewTask.Target
        /// Where the tasks are asked from: a repository no space has gets
        /// its own as the first opens.
        let spaceID: String
        let agent: CodingAgent
    }

    /// A first-run tile: a folder chosen, a link cloned or a project made,
    /// as ⌘N's sheet takes them.
    func pickFirstProject(_ way: FirstRunHelloView.Way) {
        switch way {
        case .folder:
            sideEffects.chooseFolder("Choose", window) { [weak self] folder in
                guard let folder else { return }
                self?.openFirstProject(folder)
            }
        case .gitHub: makeFirstProject(askGitHubLink())
        case .newProject: makeFirstProject(askProjectName())
        }
    }

    /// With the screen waiting; why not, there too.
    private func makeFirstProject(_ asked: AskedProject?) {
        guard let hello = firstRunHello else { return }
        switch asked {
        case .source(let source)?:
            switch startProject(source, picker: FirstRunHelloView.Way.folder.title, for: .firstRunScreen) {
            case .folder(let folder): openFirstProject(folder)
            case .making(let folder, let doing, let wait): hello.awaitProject(folder, doing: doing, making: wait)
            case .refused(let reason): hello.projectFailed(reason)
            }
        case .refused(let reason)?: hello.projectFailed(reason)
        case nil: break
        }
    }

    /// `folder`'s repository, as ⌘N's "Choose Repository…" takes it, then
    /// its first tasks on the screen; why not, there too.
    func openFirstProject(_ folder: String) {
        guard let hello = firstRunHello else { return }
        let spaceID = activeProfileID
        // Read from now on: no other pick meanwhile.
        let reading = BoundedProcess.Cancellation()
        hello.readingProject(named: (folder as NSString).lastPathComponent, reading: reading)
        pickRepository(folder, fromSpace: spaceID) { [weak self, weak hello] pick in
            guard let self, let hello, hello === firstRunHello, !reading.isCancelled else { return }
            switch pick {
            case .picked(let repository): readFirstTasks(of: repository, spaceID: spaceID, reading: reading, on: hello)
            case .notARepository(let name): hello.projectFailed("“\(name)” isn’t in a git repository: pick a repository.")
            case .failed(let message): hello.projectFailed(message)
            }
        }
    }

    /// What ⌘N reads for it: where a task starts, then the suggestions.
    private func readFirstTasks(
        of repository: NewTaskPanel.Repository, spaceID: String, reading: BoundedProcess.Cancellation, on hello: FirstRunHelloView
    ) {
        let space = taskSpace(of: repository, fromSpace: spaceID)
        let agent = defaultTaskAgent(forSpace: space.id)
        hello.readingProject(named: repository.name, reading: reading)
        let listOpenIssues = sideEffects.listOpenIssues
        Self.readNewTaskInfo(
            spaceID: space.id, folder: repository.folder, anchors: profiles.first { $0.id == space.id }?.anchors ?? [],
            readsBoard: space.readsBoard, stateDirectory: Persistence.stateDirectory
        ) { [weak self, weak hello] info in
            guard let self, let hello, !reading.isCancelled else { return }
            guard let target = info.target else {
                return hello.projectFailed(info.isGone
                    ? "“\(repository.name)” is gone: pick another."
                    : "Nirux couldn’t read the git repository “\(repository.name)”: pick another.")
            }
            let project = FirstProject(repository: repository, target: target, spaceID: spaceID, agent: agent)
            hello.onLaunch = { [weak self] in self?.launchFirstTasks($0, of: project, fetchesFirst: true) }
            Self.readTaskSuggestions(folder: repository.folder, listOpenIssues: listOpenIssues, cancellation: reading) { [weak hello] suggestions in
                hello?.showFirstTasks(
                    suggestions + [.setUpNirux], readOnlyMode: Self.readOnlyAgents.contains(agent) ? Self.readOnlyModeName(of: agent) : nil
                )
            }
        }
    }

    /// One after another, as ⌘N's Start for each: the first fetches, the
    /// next start from what it fetched. All open: the screen goes. One that
    /// can't start stops the rest, which stay with why.
    private func launchFirstTasks(_ tasks: [TaskSuggestion], of project: FirstProject, fetchesFirst: Bool) {
        guard let task = tasks.first else { return dismissFirstRunHello() }
        startFirstTask(task, of: project, fetchesFirst: fetchesFirst) { [weak self] outcome in
            guard let self, let hello = firstRunHello else { return }
            switch outcome {
            case .opened:
                hello.started(task)
                launchFirstTasks(Array(tasks.dropFirst()), of: project, fetchesFirst: false)
            case .failed(let message):
                hello.launchFailed(message)
            case .fetchFailed(let message):
                let branch = project.target.remoteBranchName ?? "origin’s branch"
                hello.onLaunch = { [weak self] in self?.launchFirstTasks($0, of: project, fetchesFirst: false) }
                hello.launchFailed("Couldn’t fetch \(branch): \(message)\nLaunch again to start from \(branch) as last fetched.")
            }
        }
    }

    /// ⌘N's Start for `task`: its read-only mode for Explain, its name from
    /// the model when the setting asks, then the first free branch of the
    /// one its name gives: the screen has no branch field to fix one taken.
    /// Set Up Nirux takes no branch.
    private func startFirstTask(
        _ task: TaskSuggestion, of project: FirstProject, fetchesFirst: Bool,
        completion: @escaping @MainActor @Sendable (NewTaskPanel.Outcome) -> Void
    ) {
        if task == .setUpNirux {
            let repository = project.repository
            guard NiruxURLRequest.directoryExists(repository.folder) else { return completion(.failed("“\(repository.name)” is gone.")) }
            guard let space = openingSpace(of: repository, fromSpace: project.spaceID) else {
                return completion(.failed(Self.anchorsLockedMessage))
            }
            setUpNirux(with: project.agent, inSpace: space, folder: repository.folder)
            return completion(.opened)
        }
        let suggested = NewTask.suggestedBranch(description: task.description, templateName: nil)
        guard !suggested.isEmpty else { return completion(.failed("No branch name comes out of “\(task.title)”.")) }
        var request = NewTask.Request(
            description: task.description, template: nil, agent: project.agent, model: nil,
            projectID: project.spaceID, place: .worktree(project.target, branch: suggested), fetchesFirst: fetchesFirst
        )
        request.route(to: project.repository.elsewhere)
        request.readOnly = Self.startsReadOnly(project.agent, description: task.description)
        let unnamed = request
        let generate = PersistedSettings.effective(Persistence.load()?.settings).generateTaskNames ? sideEffects.generateTaskNames : nil
        Task {
            let named = unnamed.applying(await generate?(task.description, LeadTools.maxTaskTitleLength))
            let branch = if case .worktree(_, let branch) = named.place { branch } else { suggested }
            Self.unusedBranch(branch, repository: project.target.repository) { [weak self] free in
                var request = named
                request.place = .worktree(project.target, branch: free)
                // The next one starts once this one's workspace is there: the last stays in front.
                self?.startTask(request, completion: { if $0 != .opened { completion($0) } }, opened: { _, _ in completion(.opened) })
            }
        }
    }
}
