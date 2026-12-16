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
    @State private var agentsExpanded = false
    @State private var browsingSpaces = false
    @FocusState private var searchFocused: Bool
    @AppStorage("animatesInterface") private var animates = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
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
        NavigationStack(path: $path) {
            sessions(home)
                .id(list.shownSpace?.id)
                .safeAreaInset(edge: .top, spacing: 0) {
                    header.background(HomeBackground.top(scheme))
                    if let conflict = list.permissionConflicts.first {
                        PermissionNotice(conflict: conflict) { list.acknowledge(conflict) }
                            .id(conflict.id)
                    }
                }
                .navigationDestination(for: SessionRoute.self) { route in
                    TaskDestination(route: route, list: list, opening: $opening)
                        .id(route)
                        .safeAreaInset(edge: .top, spacing: 0) {
                            if multiple || !list.spaces.isEmpty {
                                VStack(spacing: 4) {
                                    if multiple { pairingButton }
                                    if !list.spaces.isEmpty {
                                        switcher(list.space(of: route)?.id)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.bottom, 4)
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
                .navigationTitle("Sessions")
                .toolbar(.hidden, for: .navigationBar)
                .onChange(of: list.shownSpace?.id) { historyExpanded = false }
                .onChange(of: filter) { historyExpanded = false }
                .onChange(of: opened, initial: true) {
                    guard let ring = opened else { return }
                    browsingSpaces = false
                    choosing = false
                    renaming = false
                    // Why: the ring tapped is what the user asked to see: what's up over the list closes, and a task open
                    // underneath keeps its draft, one Back away.
                    (replying, reviewing, confirmingUnpair) = (nil, nil, false)
                    opening = ring
                    if path.last?.id != ring.task { path.append(SessionRoute(id: ring.task)) }
                    opened = nil
                }
                .onChange(of: path) {
                    if let route = path.last { list.didOpen(route) }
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
                .sheet(isPresented: $browsingSpaces) {
                    SpacePicker(spaces: list.spaces, selected: path.last.map { list.space(of: $0)?.id } ?? list.shownSpace?.id,
                                choose: switchSpace)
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
    }

    private func sessions(_ home: TaskList.Home) -> some View {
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
            let detailed = hasQuery || filter != .all
            if !detailed && !home.agents.isEmpty { agents(home, detailed: home.agents.count == 1) }
            filters(home)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            if detailed && !home.agents.isEmpty { agents(home, detailed: true) }
            if foldsHistory && !home.history.isEmpty {
                historyButton(home)
                if historyExpanded { taskSections(home.history, history: true) }
            }
            taskSections(home.groups, history: false)
            if !foldsHistory { taskSections(home.history, history: true) }
        }
        .listSectionSpacing(6)
        .contentMargins(.top, 4, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .background(HomeBackground())
    }

    private func agents(_ home: TaskList.Home, detailed: Bool) -> some View {
        Section {
            if !detailed {
                AgentShelf(agents: home.portraits, list: list, showsSpace: list.shownSpace == nil,
                           expanded: $agentsExpanded, open: open)
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(AgentPane(character: nil))
            }
            if detailed || agentsExpanded {
                ForEach(detailed ? home.agents : home.portraits) { agent in
                    agentRow(agent)
                        .listRowInsets(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
                        .listRowBackground(AgentPane(character: agent.character))
                        .listRowSeparatorTint(.white.opacity(0.14))
                        .environment(\.colorScheme, .dark)
                }
            }
        }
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
                    Text("Sessions · \(home.taskCount)").foregroundStyle(.secondary)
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
        let showsSpace = hasQuery || list.shownSpace == nil
        return ForEach(groups) { group in
            Section {
                ForEach(group.tasks, id: \.id) { task in
                    SessionRow(task: task, list: list, history: history, expanded: filter == .needsYou,
                               showsSpace: showsSpace,
                               open: { open(SessionRoute(id: task.id)) }, review: review, reply: reply)
                        .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                        .listRowSeparatorTint(.secondary.opacity(0.2))
                }
            } header: {
                if history && !foldsHistory && group.id == groups.first?.id {
                    Text("History").font(.title2.bold()).foregroundStyle(Color.primary)
                }
            }
        }
    }

    private var moves: Bool {
        animates && !reduceMotion && phase == .active && path.isEmpty && replying == nil && reviewing == nil
    }

    private func filters(_ home: TaskList.Home) -> some View {
        let news = home.newsCount
        let needing = home.requestCount
        let stacked = typeSize.isAccessibilitySize || (typeSize > .large && (news > 0 || home.taskCount >= 100))
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout(spacing: 4))
        return layout {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text("Sessions").font(.title3.bold())
                Text(home.taskCount, format: .number).font(.subheadline.bold()).monospacedDigit().foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if !stacked { Spacer(minLength: 0) }
            HStack(spacing: 4) {
                filterButton(.followed) {
                    HStack(spacing: 4) {
                        Image(systemName: filter == .followed ? "star.fill" : "star")
                        if news > 0 { Text(news, format: .number) }
                    }
                    .accessibilityLabel("Following").accessibilityValue("\(news) new")
                }
                filterButton(.needsYou) {
                    HStack(spacing: 5) {
                        if typeSize <= .large { Image(systemName: "bubble.left").accessibilityHidden(true) }
                        Text(needing == 0 ? "Needs You" : "Needs You · \(needing)")
                    }
                    .font(.footnote.weight(.semibold))
                    .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
                }
            }
        }
    }

    private func filterButton(_ kind: TaskList.Filter, @ViewBuilder label: () -> some View) -> some View {
        let selected = kind == filter
        return Button { filter = selected ? .all : kind } label: {
            label()
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 34)
                .foregroundStyle(selected ? .white : Color.accentColor)
                .background(selected ? Color.accentColor : .clear, in: .capsule)
                .frame(minHeight: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint(selected ? "Show all sessions" : "Filter sessions and agents")
    }

    private func review(_ request: TaskRequest) {
        reviewing = request
    }

    private func reply(_ request: TaskRequest) {
        replying = request
    }

    private func agentRow(_ agent: AgentRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            NavigationLink(value: SessionRoute(agent, in: list)) {
                AgentTitle(agent: agent, activity: list.activity(agent),
                           step: agent.task.flatMap { list.digests[$0.id]?.steps.last }, animates: moves)
                Spacer(minLength: 4)
                if let task = agent.task {
                    SessionMarks(list: list, task: task)
                } else if !agent.isLead {
                    Image(systemName: "lock").accessibilityLabel("Profile only")
                }
            }
            if let task = agent.task {
                ForEach(list.requests(task)) { request in
                    RequestBody(request: request, list: list, review: review, reply: reply)
                }
            }
        }
        .swipeActions(edge: .leading) {
            if let task = agent.task { FollowButton(list: list, task: task) }
        }
    }

    private var multiple: Bool { phone.pairings.saved.count > 1 }

    private var pairingButton: some View {
        Button { choosing = true } label: {
            Label(phone.pairings.label(for: pairing), systemImage: "server.rack")
                .lineLimit(1).truncationMode(.middle).font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("Choose a Nirux")
        .accessibilityValue(pairing.address)
    }

    private func open(_ route: SessionRoute) {
        searchFocused = false
        path.append(route)
    }

    private func switcher(_ selected: String?) -> some View {
        SpaceSwitcher(spaces: list.spaces, selected: selected, browsing: $browsingSpaces, choose: switchSpace)
    }

    private func switchSpace(_ id: String?) {
        browsingSpaces = false
        let destination = list.switchSpace(to: id, leaving: path.last)
        opening = nil
        resetSearch()
        agentsExpanded = false
        historyExpanded = false
        path = destination.map { [$0] } ?? []
    }

    private func resetSearch() {
        searchFocused = false
        searching = false
        query = ""
        filter = .all
    }

    private var header: some View {
        VStack(spacing: 4) {
            if multiple { pairingButton }
            HStack(spacing: 5) {
                if searching {
                    HStack {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("All spaces, including history", text: $query)
                            .focused($searchFocused)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .onAppear { searchFocused = true }
                        if !query.isEmpty {
                            Button("Clear", systemImage: "xmark.circle.fill") { query = "" }
                        }
                    }
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .background(.quaternary, in: .capsule)
                    Button("Done", systemImage: "checkmark", action: resetSearch)
                        .frame(width: 44, height: 44)
                } else {
                    switcher(list.shownSpace?.id)
                    Button("Search", systemImage: "magnifyingglass") {
                        filter = .all
                        searching = true
                    }
                        .frame(width: 44, height: 44)
                        .glassEffect(in: .circle)
                    more.frame(width: 44, height: 44).glassEffect(in: .circle)
                }
            }
            .labelStyle(.iconOnly)
        }
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    private var more: some View {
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
        } else if let card = list.cards.first(where: { $0.id == id }) {
            AgentCard(card: card, activity: list.activity(.card(card)))
        } else if id.hasPrefix("agent:"), list.loaded {
            AgentUnavailable()
        } else if let task = list.tasks.first(where: { $0.id == id }) {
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
