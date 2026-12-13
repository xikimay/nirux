import NiruxCore
import SwiftUI

/// The tasks of one space or all: what needs the user first, then what works.
struct TasksTab: View {
    @Bindable var list: TaskList
    let phone: Phone
    /// The ring tapped, its task opened once it's set.
    @Binding var opened: Ringer.Opened?
    /// Why this iPhone won't ring, when it won't.
    let silence: String?
    @State private var replying: Replying?
    @State private var reviewing: Replying?
    @State private var confirmingUnpair = false
    @State private var path: [String]
    /// The wait to show once its task opens, while that task is open.
    @State private var opening: Ringer.Opened?

    init(list: TaskList, phone: Phone, opened: Binding<Ringer.Opened?>, silence: String?) {
        self.list = list
        self.phone = phone
        _opened = opened
        self.silence = silence
        #if DEBUG && targetEnvironment(simulator)
        let task = UserDefaults.standard.string(forKey: "openTask")
        _path = State(initialValue: task.map { [$0] } ?? [])
        _opening = State(initialValue: task.map { Ringer.Opened(task: $0, review: UserDefaults.standard.string(forKey: "openWait")) })
        #else
        _path = State(initialValue: [])
        #endif
    }

    struct Replying: Identifiable {
        let task: NiruxCloud.TaskSummary
        let wait: NiruxCloud.Wait
        var id: String { wait.id }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if let failure = list.failure {
                    Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if let silence {
                    Label(silence, systemImage: "bell.slash").foregroundStyle(.secondary)
                }
                section("Needs You", list.needsYou) { task in
                    NavigationLink(value: task.id) {
                        NeedsYouRow(task: task, list: list) { wait, allow in
                            if allow, wait.pushesOrMerges {
                                reviewing = Replying(task: task, wait: wait)
                            } else {
                                Task { await list.answer(task, .permission(wait: wait.id, allow: allow), wait: wait, among: list.waits(task)) }
                            }
                        } reply: { replying = Replying(task: task, wait: $0) }
                    }
                }
                section("Working", list.working) { task in
                    NavigationLink(value: task.id) {
                        VStack(alignment: .leading, spacing: 8) {
                            TaskTitle(task: task)
                            StepChips(steps: list.digests[task.id]?.steps ?? [])
                        }
                    }
                }
                section("Others", list.others) { task in NavigationLink(value: task.id) { TaskTitle(task: task) } }
            }
            .taskDestinations(list, opening: $opening)
            .overlay {
                if !list.loaded {
                    ProgressView()
                } else if list.shown.isEmpty && list.failure == nil {
                    ContentUnavailableView("No Tasks", systemImage: "tray", description: Text("Tasks you start in Nirux Cloud show here."))
                }
            }
            .navigationTitle(list.shownSpace?.name ?? "Tasks")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { spaceMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Unpair This iPhone", systemImage: "iphone.slash", role: .destructive) { confirmingUnpair = true }
                    }
                }
            }
            .refreshable { await list.load() }
            .onChange(of: opened, initial: true) {
                guard let ring = opened else { return }
                // Why: the ring tapped is what the user asked to see: what's up over the list closes, and a task open
                // underneath keeps its draft, one Back away.
                (replying, reviewing, confirmingUnpair) = (nil, nil, false)
                opening = ring
                if path.last != ring.task { path.append(ring.task) }
                opened = nil
            }
            .onChange(of: path) {
                if let task = opening?.task, !path.contains(task) { opening = nil }
            }
            .sheet(item: $replying) { replying in
                ReplySheet(replying: replying, refusal: list.refusal(replying.wait, in: replying.task), link: list.link) { text, pictures in
                    await list.reply(text, pictures: pictures, to: replying.task, target: .wait(replying.wait)) { list.waits(replying.task) }
                }
            }
            .sheet(item: $reviewing) { reviewing in
                PermissionSheet(
                    task: reviewing.task, wait: reviewing.wait, list: list, waits: list.waits(reviewing.task)
                )
            }
            .confirmationDialog("Unpair this iPhone?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) { Task { await phone.unpair() } }
            } message: {
                Text("To use Nirux here again, pair it from your Mac.")
            }
        }
    }

    private var spaceMenu: some View {
        Menu {
            Picker("Space", selection: Binding { list.shownSpace?.id } set: { list.space = $0 }) {
                Text("All Spaces").tag(String?.none)
                ForEach(list.spaces, id: \.id) { Text($0.name).tag(Optional($0.id)) }
            }
        } label: {
            Label("Spaces", systemImage: "square.stack.3d.up")
        }
        .disabled(list.spaces.isEmpty)
    }

    @ViewBuilder
    private func section(_ title: String, _ tasks: [NiruxCloud.TaskSummary], row: @escaping (NiruxCloud.TaskSummary) -> some View) -> some View {
        if !tasks.isEmpty {
            Section(title) { ForEach(tasks, id: \.id, content: row) }
        }
    }
}

extension View {
    /// Opens a task by its id from the list's tasks, and the wait of the
    /// ring `opening` over it.
    func taskDestinations(_ list: TaskList, opening: Binding<Ringer.Opened?> = .constant(nil)) -> some View {
        navigationDestination(for: String.self) { id in
            TaskDestination(id: id, list: list, opening: opening)
        }
    }
}

private struct TaskDestination: View {
    let id: String
    let list: TaskList
    @Binding var opening: Ringer.Opened?
    /// The loads started when this asked the list again.
    @State private var asked: Int?

    var body: some View {
        if let task = list.tasks.first(where: { $0.id == id }) {
            TaskView(task: task, list: list, opening: $opening)
        } else if let asked, list.listed > asked {
            ContentUnavailableView("No Such Task", systemImage: "questionmark.circle", description: Text("It may have been removed."))
        } else if let asked, list.landed > asked {
            ContentUnavailableView {
                Label("Couldn’t Read the Tasks", systemImage: "exclamationmark.triangle")
            } description: {
                Text(list.failure ?? "")
            } actions: {
                Button("Try Again") { self.asked = nil }
            }
        } else {
            // A task the list doesn't know yet, a ring's started since its last read maybe: read once more by a later load.
            // Why: the load outlives this view, which TaskView replaces once the list has the task.
            ProgressView().onAppear {
                asked = list.loads
                Task { await list.load() }
            }
        }
    }
}

struct TaskTitle: View {
    let task: NiruxCloud.TaskSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(task.title).font(.headline)
            Text(Self.line(task, status: TaskList.status(task))).font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// "Claude online · idle": the agent, where it runs, and a status the
    /// sections don't already say.
    static func line(_ task: NiruxCloud.TaskSummary, status: NiruxCloud.Status?) -> String {
        let agent = switch task.agent.flatMap(NiruxCloud.Agent.init(rawValue:)) {
        case .claude?: "Claude"
        case .codex?: "Codex"
        case .agy?: "Antigravity"
        case nil: "An agent"
        }
        let place = task.owner == .mac ? "on your Mac" : "online"
        let said = switch status {
        case .idle?: " · idle"
        case .stopped?: " · stopped"
        default: ""
        }
        return "\(agent) \(place)\(said)"
    }
}

private struct NeedsYouRow: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let answer: (NiruxCloud.Wait, Bool) -> Void
    let reply: (NiruxCloud.Wait) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TaskTitle(task: task)
            ForEach(list.waits(task), id: \.id) { wait in
                ask(wait)
                if let refusal = list.refusal(wait, in: task) {
                    Text(refusal).font(.footnote).foregroundStyle(.orange)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func ask(_ wait: NiruxCloud.Wait) -> some View {
        switch wait.ask {
        case _ where list.isAnswered(wait, in: task):
            Label("Answered: the agent goes on once it reads it.", systemImage: "checkmark.circle")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        case .permission(let tool, let summary):
            VStack(alignment: .leading, spacing: 6) {
                Label("Asks to use \(tool)", systemImage: "hand.raised").font(.subheadline.weight(.semibold))
                Text(summary).font(.caption.monospaced()).lineLimit(4).foregroundStyle(.secondary)
                HStack {
                    Button("Deny", role: .destructive) { answer(wait, false) }.buttonStyle(.glass)
                    Button(wait.pushesOrMerges ? "Allow…" : "Allow") { answer(wait, true) }.buttonStyle(.glassProminent)
                }
                .disabled(list.isAnswering(wait, in: task))
            }
        case .reply(let said):
            VStack(alignment: .leading, spacing: 6) {
                Text(said ?? "The agent waits for your reply.").font(.subheadline).lineLimit(4)
                Button("Reply", systemImage: "arrowshape.turn.up.left") { reply(wait) }
                    .buttonStyle(.glass)
                    .disabled(list.isAnswering(wait, in: task))
            }
        }
    }
}

/// The agent's last few steps, newest last.
struct StepChips: View {
    let steps: [NiruxCloud.Step]

    var body: some View {
        if !steps.isEmpty {
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(Array(steps.suffix(5).enumerated()), id: \.offset) { _, step in
                        HStack(spacing: 4) {
                            Image(systemName: step.symbol)
                            Text(step.shown).lineLimit(1)
                        }
                        .font(.caption)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .glassEffect(in: .capsule)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .defaultScrollAnchor(.trailing)
        }
    }
}

private struct ReplySheet: View {
    let replying: TasksTab.Replying
    let refusal: String?
    let link: PhoneLink
    let send: (String, [NiruxCloud.Picture]) async -> String?
    @State private var photos = ReplyPhotos()
    @State private var text = ""
    @State private var sending = false
    @State private var said: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if case .reply(let said?) = replying.wait.ask {
                    Section("\(replying.task.title) asks") { Text(said) }
                }
                Section {
                    ReplyPhotoPreviews(photos: $photos)
                    TextField("Reply", text: $text, axis: .vertical).lineLimit(3...8)
                    ReplyPhotoPicker(photos: $photos, link: link)
                } header: {
                    Text("Your reply")
                } footer: {
                    if let refusal = said ?? refusal { Text(refusal).foregroundStyle(.orange) }
                }
            }
            .disabled(sending)
            .navigationTitle("Reply")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        sending = true
                        Task {
                            said = await send(text.trimmingCharacters(in: .whitespacesAndNewlines), photos.pictures)
                            if said == nil { dismiss() }
                            sending = false
                        }
                    }
                    .disabled(sending || !photos.canSend(text))
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

extension NiruxCloud.Step {
    /// "Edit Phone.swift": the tool and the file, or the words.
    var shown: String {
        switch self {
        case .tool(let tool, let target):
            let shown = target.contains(" ") || !target.contains("/") ? target : (target as NSString).lastPathComponent
            return shown.isEmpty ? tool : "\(tool) \(shown)"
        case .text(let text): return text
        case .unread: return "…"
        }
    }

    var symbol: String {
        guard case .tool(let tool, _) = self else {
            if case .unread = self { return "ellipsis" }
            return "text.bubble"
        }
        return switch tool.lowercased() {
        case "read": "doc.text"
        case "edit", "write", "multiedit", "apply_patch": "pencil"
        case "bash", "shell", "exec": "terminal"
        case "grep", "glob", "search": "magnifyingglass"
        case let web where web.hasPrefix("web"): "globe"
        default: "hammer"
        }
    }
}
