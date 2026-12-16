import NiruxCore
import SwiftUI

struct TasksView: View {
    @Bindable var list: TaskList
    let phone: Phone
    let pairing: PhonePairings.Saved
    /// The ring tapped, its task opened once it's set.
    @Binding var opened: Ringer.Opened?
    /// Why this iPhone won't ring, when it won't.
    let silence: String?
    @State private var replying: TaskRequest?
    @State private var reviewing: TaskRequest?
    @State private var confirmingUnpair = false
    @State private var choosing = false
    @State private var renaming = false
    @State private var name = ""
    @State private var path: [SessionRoute]
    /// The wait to show once its task opens, while that task is open.
    @State private var opening: Ringer.Opened?
    @State private var filter = TaskList.Filter.all
    @State private var query = ""
    @State private var searching = false
    @State private var historyExpanded = false
    @State private var selected: Asked?
    @State private var folded = false
    @AppStorage("animatesInterface") private var animates = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    init(list: TaskList, phone: Phone, pairing: PhonePairings.Saved, opened: Binding<Ringer.Opened?>, silence: String?) {
        self.list = list
        self.phone = phone
        self.pairing = pairing
        _opened = opened
        self.silence = silence
        #if DEBUG && targetEnvironment(simulator)
        let task = UserDefaults.standard.string(forKey: "openTask")
        _path = State(initialValue: task.map { [SessionRoute(id: $0)] } ?? [])
        _opening = State(initialValue: task.map { Ringer.Opened(task: $0, review: UserDefaults.standard.string(forKey: "openWait")) })
        #else
        _path = State(initialValue: [])
        #endif
    }

    var body: some View {
        let home = list.home(filter, matching: query)
        NavigationStack(path: $path) { navigation(home) }
    }

    private func sessionList(_ home: TaskList.Home) -> some View {
        ScrollViewReader { scroll in sessions(home, scroll: scroll) }
            .safeAreaInset(edge: .top, spacing: 0) {
                if multiple && !searching {
                    HStack {
                        Button { choosing = true } label: {
                            Label(phone.pairings.label(for: pairing), systemImage: "server.rack")
                                .lineLimit(1).truncationMode(.middle)
                        }
                        .accessibilityLabel("Choose a Nirux")
                        .accessibilityValue(pairing.address)
                        Spacer(minLength: 4)
                        spaceMenu
                    }
                    .buttonStyle(.glass)
                    .padding(.horizontal, 16).padding(.vertical, 4)
                }
                if let conflict = list.permissionConflicts.first {
                    PermissionNotice(conflict: conflict) { list.acknowledge(conflict) }
                        .id(conflict.id)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { requestCard(home) }
            .navigationDestination(for: SessionRoute.self) { route in
                TaskDestination(route: route, list: list, opening: $opening)
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if multiple {
                            Label(phone.pairings.label(for: pairing), systemImage: "server.rack")
                                .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth: .infinity).padding(.vertical, 4)
                                .background(.bar)
                        }
                    }
            }
            .overlay {
                if !list.loaded {
                    ProgressView()
                } else if home.isEmpty && list.failure == nil && !list.incomplete {
                    Group {
                        if hasQuery {
                            ContentUnavailableView.search(text: query)
                        } else if filter == .followed {
                            ContentUnavailableView(
                                "No Followed Tasks", systemImage: "star",
                                description: Text("Swipe right on a task or tap its star to follow it here. Notifications stay the same.")
                            )
                        } else if filter == .needsYou {
                            ContentUnavailableView(
                                "Nothing Needs You", systemImage: "checkmark.circle",
                                description: Text("Your agents’ questions and permission requests show here.")
                            )
                        } else {
                            ContentUnavailableView("No Tasks", systemImage: "tray", description: Text("Tasks you start in Nirux Cloud show here."))
                        }
                    }
                    .allowsHitTesting(false)
                }
            }
    }

    private func searchableSessions(_ home: TaskList.Home) -> some View {
        sessionList(home)
            .navigationTitle("Sessions")
            .navigationBarTitleDisplayMode(multiple ? .inline : .automatic)
            .searchable(text: $query, isPresented: $searching, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "All spaces, including history")
            .onChange(of: list.shownSpace?.id) { historyExpanded = false }
            .onChange(of: filter) { historyExpanded = false }
            .toolbar {
                if !multiple {
                    ToolbarItem(placement: .topBarLeading) { spaceMenu }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Search", systemImage: "magnifyingglass") { searching = true }
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Menu("More", systemImage: "ellipsis") {
                        Button("Refresh", systemImage: "arrow.clockwise") { Task { await list.load() } }
                        Toggle("Animate the interface", systemImage: "figure.walk.motion", isOn: $animates)
                        Section(pairing.address) {
                            Button("Add a Nirux", systemImage: "qrcode.viewfinder", action: phone.scan)
                            Button("Rename This Nirux", systemImage: "pencil") {
                                name = pairing.name
                                renaming = true
                            }
                            Button("Unpair This iPhone", systemImage: "iphone.slash", role: .destructive) { confirmingUnpair = true }
                        }
                    }
                }
            }
    }

    private func navigation(_ home: TaskList.Home) -> some View {
        searchableSessions(home)
            .onChange(of: opened, initial: true) { _, ring in openRing(ring) }
            .onChange(of: path) {
                if let task = opening?.task, !path.contains(where: { $0.id == task }) { opening = nil }
            }
            .onChange(of: list.tasks.map(\.id)) { _, ids in
                if let replying, !ids.contains(replying.task.id) { self.replying = nil }
                if let reviewing, !ids.contains(reviewing.task.id) { self.reviewing = nil }
            }
            .sheet(item: $replying) { replying in
                ReplySheet(request: replying, list: list)
            }
            .sheet(item: $reviewing) { reviewing in
                PermissionSheet(
                    task: reviewing.task, wait: reviewing.wait, list: list, waits: list.waits(reviewing.task)
                )
            }
            .sheet(isPresented: $choosing) { PairingPicker(phone: phone) }
            .alert("Rename This Nirux", isPresented: $renaming) {
                TextField(pairing.address, text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") { phone.rename(pairing.id, to: name) }
            } message: {
                Text("Choose a name for \(pairing.address) on this iPhone.")
            }
            .confirmationDialog("Unpair from \(pairing.address)?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) {
                    Task { await phone.unpair(pairing) }
                }
            } message: {
                Text("This removes its drafts, photos, queued messages and follows from this iPhone. To reconnect, pair again from your Mac.")
            }
    }

    @ViewBuilder
    private func requestCard(_ home: TaskList.Home) -> some View {
        if !inline, let page = list.page(in: home, selected: selected) {
            RequestCard(
                page: page, list: list, selected: $selected, folded: $folded,
                open: openRequest, review: review, reply: reply
            )
            .background {
                LinearGradient(colors: [.clear, Color(uiColor: .systemGroupedBackground)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    private func openRequest(_ task: String) {
        path.append(SessionRoute(id: task, binding: list.leadBinding(for: task)))
    }

    private func openRing(_ ring: Ringer.Opened?) {
        guard let ring else { return }
        defer { opened = nil }
        guard list.notes.value.leadScopes?[ring.task] == nil else { return }
        choosing = false
        renaming = false
        // Keep the previous task and its draft one Back away.
        (replying, reviewing, confirmingUnpair) = (nil, nil, false)
        opening = ring
        if path.last?.id != ring.task { path.append(SessionRoute(id: ring.task)) }
    }

    private func sessions(_ home: TaskList.Home, scroll: ScrollViewProxy) -> some View {
        List {
            if let failure = list.failure {
                // Why: only a list that didn't read leaves all of it old; a journal that didn't says so itself.
                let old = list.listed < list.landed ? list.readAt : nil
                Label(failure + (old.map { " Last read \($0.formatted(.relative(presentation: .named)))." } ?? ""),
                      systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if list.incomplete {
                Label("Some sessions couldn’t be read. Refresh to try again.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if let failure = list.notes.failure {
                Label(failure, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if let silence {
                Label(silence, systemImage: "bell.slash").foregroundStyle(.secondary)
            }
            filters
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            if foldsHistory && !home.history.isEmpty {
                historyButton(home)
                if historyExpanded {
                    taskSections(home.history, history: true)
                }
            }
            if !home.agents.isEmpty {
                Section {
                    ForEach(home.agents, id: \.displayID) { agent in
                        agentRow(agent)
                            .listRowInsets(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
                            .listRowBackground(AgentPane(character: agent.character))
                            .listRowSeparatorTint(.white.opacity(0.14))
                            .environment(\.colorScheme, .dark)
                    }
                } header: {
                    agentHeader(home, scroll: scroll)
                }
            }
            taskSections(home.groups, history: false)
            if !foldsHistory {
                taskSections(home.history, history: true)
            }
        }
        .animation(moves && !searching ? .snappy(duration: 0.4) : nil, value: home.agents.map(\.id))
        .listSectionSpacing(12)
        .scrollContentBackground(.hidden)
        .background(HomeBackground())
    }

    private var hasQuery: Bool { query.contains { !$0.isWhitespace } }
    private var foldsHistory: Bool { filter == .all && !hasQuery }

    private func historyButton(_ home: TaskList.Home) -> some View {
        Button {
            historyExpanded.toggle()
        } label: {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
            layout {
                if home.groups.isEmpty && home.agents.isEmpty && !list.incomplete && list.failure == nil {
                    Text("No current tasks").foregroundStyle(.secondary)
                } else if historyExpanded && !home.groups.isEmpty {
                    Text("Tasks · \(home.taskCount)").foregroundStyle(.secondary)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
                HStack(spacing: 6) {
                    Label("History · \(home.historyCount)", systemImage: "clock.arrow.circlepath")
                    Image(systemName: historyExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.bold()).accessibilityHidden(true)
                }
                .foregroundStyle(.tint)
            }
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityValue(historyExpanded ? "Expanded" : "Collapsed")
        .listRowBackground(Color.clear)
        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
    }

    private func taskSections(_ groups: [TaskList.Group], history: Bool) -> some View {
        ForEach(groups) { group in
            Section {
                ForEach(group.tasks, id: \.id) { task in row(task, history: history) }
            } header: {
                let showTitle = (!history || !foldsHistory) && group.id == groups.first?.id
                let showSpace = list.shownSpace == nil || hasQuery
                if showTitle || showSpace {
                    let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) :
                        AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 8))
                    layout {
                        if showTitle {
                            Text(history ? "History" : "Tasks").font(.title2.bold()).foregroundStyle(Color.primary)
                        }
                        if showSpace {
                            Label(group.space?.name ?? "No Space", systemImage: "square.stack.3d.up")
                                .font(.subheadline.weight(.medium)).foregroundStyle(Color.secondary)
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 8, trailing: 4))
                }
            }
        }
    }

    private func agentHeader(_ home: TaskList.Home, scroll: ScrollViewProxy) -> some View {
        HStack {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Agents").font(.title.bold()).foregroundStyle(Color.primary)
                Text(home.agents.count, format: .number)
                    .font(.subheadline.bold()).monospacedDigit()
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.quaternary, in: .capsule)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if let first = home.groups.first?.tasks.first {
                Spacer()
                Button { scroll.scrollTo(first.id, anchor: .top) } label: {
                    Label("Tasks · \(home.taskCount)", systemImage: "arrow.down")
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.tint.opacity(0.1), in: .capsule)
                }
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                    .accessibilityLabel("Jump to tasks").accessibilityValue("\(home.taskCount)")
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 8, trailing: 4))
    }

    private var moves: Bool {
        animates && !reduceMotion && phase == .active && path.isEmpty && replying == nil && reviewing == nil
    }

    private var inline: Bool { filter == .needsYou || searching || !query.isEmpty || typeSize.isAccessibilitySize }

    private var filters: some View {
        let found = list.found(query)
        let news = found.count(where: list.hasNews)
        let needing = found.count(where: list.needsYou) + list.foundCards(query).count { list.activity(.card($0)) == .asking }
        return Picker("Show", selection: $filter) {
            Text("All").tag(TaskList.Filter.all)
            Text(news == 0 ? "Following" : "Following · \(news)").tag(TaskList.Filter.followed)
            Text(needing == 0 ? "Needs You" : "Needs You · \(needing)").tag(TaskList.Filter.needsYou)
        }
        .pickerStyle(.segmented)
    }

    private func review(_ request: TaskRequest) {
        reviewing = request
    }

    private func reply(_ request: TaskRequest) {
        replying = request
    }

    @ViewBuilder
    private func agentRow(_ agent: AgentRow) -> some View {
        switch agent {
        case .journal(_, let task): row(task, agent: agent)
        case .card:
            NavigationLink(value: SessionRoute(id: agent.id, cardSpace: agent.space?.id)) {
                AgentTitle(agent: agent, readOnly: agent.isLead, activity: list.activity(agent), step: nil, animates: moves)
            }
        }
    }

    private func row(_ task: NiruxCloud.TaskSummary, agent: AgentRow? = nil, history: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink(value: SessionRoute(id: task.id, binding: list.binding(of: task.id))) {
                if let agent {
                    AgentTitle(
                        agent: agent, readOnly: agent.isLead && list.destination(task.id) == nil,
                        activity: list.activity(task), step: list.digests[task.id]?.steps.last, animates: moves
                    )
                } else {
                    TaskTitle(task: task, activity: list.activity(task), history: history)
                }
                Spacer(minLength: 4)
                if list.notes.value.hasDraft(task.id) {
                    Image(systemName: "pencil").foregroundStyle(.secondary).accessibilityLabel("Draft")
                }
                if list.hasNews(task) {
                    Circle().fill(Color.accentColor).frame(width: 9, height: 9).accessibilityLabel("New activity")
                } else if list.notes.value.follows(task.id) {
                    Image(systemName: "star.fill").foregroundStyle(.secondary).accessibilityLabel("Following")
                }
            }
            if list.needsYou(task) {
                if inline {
                    ForEach(list.requests(task)) { request in
                        RequestBody(request: request, list: list, review: review, reply: reply)
                    }
                }
            } else if task.role == nil, TaskList.status(task) == .working {
                StepChips(steps: list.digests[task.id]?.steps ?? [])
            }
        }
        .swipeActions(edge: .leading) { FollowButton(list: list, task: task) }
    }

    private var multiple: Bool { phone.pairings.saved.count > 1 }

    private var spaceMenu: some View {
        Menu {
            Picker("Space", selection: Binding { list.shownSpace?.id } set: { list.space = $0 }) {
                Text("All Spaces").tag(String?.none)
                ForEach(list.spaces, id: \.id) { Text($0.name).tag(Optional($0.id)) }
            }
        } label: {
            HStack(spacing: 6) {
                if !multiple { Image(systemName: "square.stack.3d.up") }
                Text(list.shownSpace?.name ?? "All Spaces").lineLimit(1).frame(maxWidth: multiple ? 90 : nil)
                Image(systemName: "chevron.down").font(.caption.weight(.semibold))
            }
        }
        .accessibilityLabel("Space")
        .accessibilityValue(list.shownSpace?.name ?? "All Spaces")
        .disabled(list.spaces.isEmpty)
    }
}

private struct SessionRoute: Hashable {
    let id: String
    var binding: AgentBinding?
    var cardSpace: String?
}

private struct AgentUnavailable: View {
    var body: some View {
        ContentUnavailableView("Agent Unavailable", systemImage: "person.crop.circle.badge.questionmark",
                               description: Text("Return to Sessions to see the agents currently shared by your Mac."))
    }
}

private struct TaskDestination: View {
    let route: SessionRoute
    private var id: String { route.id }
    let list: TaskList
    @Binding var opening: Ringer.Opened?
    /// The loads started when this asked the list again.
    @State private var asked: Int?

    var body: some View {
        if let binding = route.binding {
            if let task = list.task(for: binding), task.id == id {
                TaskView(task: task, list: list, opening: $opening)
            } else {
                AgentUnavailable()
            }
        } else if let card = list.cards.first(where: { $0.id == id && $0.space.id == route.cardSpace }) {
            AgentCard(card: card, activity: list.activity(.card(card)))
        } else if id.hasPrefix("agent:"), list.loaded {
            AgentUnavailable()
        } else if let task = list.tasks.first(where: { $0.id == id && !$0.requiresLeadAccess }) {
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
    let activity: TaskList.Activity
    let history: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: activity.symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(activity == .asking ? Color.orange : activity == .working ? .green : .secondary)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(task.title).font(.headline)
                Text(Self.line(task, status: nil) + " · " + activity.title)
                    .font(.footnote).foregroundStyle(.secondary)
                if task.owner != task.wanted {
                    Text("Transfer pending").font(.footnote)
                } else if activity == .stopped && !history {
                    Text("Check delivery").font(.footnote)
                }
            }
        }
    }

    /// "Claude online · idle": the agent, where it runs, and its status.
    static func line(_ task: NiruxCloud.TaskSummary, status: NiruxCloud.Status?) -> String {
        let place = task.owner == .mac ? "on your Mac" : "online"
        let said = switch status {
        case .working?: " · working"
        case .needsYou?: " · needs you"
        case .idle?: " · idle"
        case .stopped?: " · stopped"
        case nil: ""
        }
        return "\(task.agentName) \(place)\(said)"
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
    let request: TaskRequest
    let list: TaskList
    @State private var preparation: ReplyPhotos.Preparation?
    @State private var sending = false
    @State private var said: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let task = request.task
        let wait = request.wait
        let activation = list.notes.activation
        let text = list.notes.draftText(task.id, wait: wait.id)
        let photos = list.notes.draftPhotos(task.id, wait: wait.id, preparing: $preparation)
        NavigationStack {
            Form {
                if case .reply(let said?) = wait.ask {
                    Section("\(task.title) asks") { Text(said) }
                }
                Section {
                    ReplyPhotoPreviews(photos: photos)
                    TextField("Reply", text: text, axis: .vertical).lineLimit(3...8)
                    ReplyPhotoPicker(photos: photos, support: .check(list.link), notes: list.notes, activation: activation)
                } header: {
                    Text("Your reply")
                } footer: {
                    if let refusal = said ?? list.refusal(wait, in: task) { Text(refusal).foregroundStyle(.orange) }
                }
            }
            .disabled(sending)
            .navigationTitle("Reply")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", role: .cancel) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Send") {
                        let draft = text.wrappedValue
                        let attachments = photos.wrappedValue
                        guard list.notes.isActive(activation), !sending, attachments.canSend(draft) else { return }
                        let submission = ThreadSubmission(
                            after: list.journal(of: task).last?.seq ?? 0, wait: wait.id,
                            text: draft, images: attachments.pictures.map(\.id)
                        )
                        sending = true
                        Task {
                            guard list.notes.isActive(activation) else { return }
                            let result = await list.reply(submission.message, pictures: attachments.pictures, to: task, target: .wait(wait)) {
                                list.waits(task)
                            }
                            guard list.notes.isActive(activation) else { return }
                            said = result
                            if said == nil {
                                list.notes.clearSubmitted(submission, in: task.id)
                                dismiss()
                            }
                            sending = false
                        }
                    }
                    .disabled(sending || !photos.wrappedValue.canSend(text.wrappedValue))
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

struct FollowButton: View {
    let list: TaskList
    let task: NiruxCloud.TaskSummary

    var body: some View {
        let following = list.notes.value.follows(task.id)
        Button(following ? "Unfollow" : "Follow", systemImage: following ? "star.fill" : "star") {
            list.toggleFollow(task)
        }
    }
}
