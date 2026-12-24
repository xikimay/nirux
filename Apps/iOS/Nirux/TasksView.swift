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
    @State private var reviewing: TaskRequest?
    @State private var confirmingUnpair = false
    @State private var panel: Panel?
    @State private var renaming = false
    @State private var showsStop = false
    @State private var stopped: [StopNotice] = []
    /// Until what covered the home is gone for good.
    @State private var holdsStops = false
    /// What Stops gave while something covered the home, or another alert was up.
    @State private var waitingStops: [StopNotice] = []
    @State private var name = ""
    @State private var path: [SessionRoute]
    /// The wait to show once its task opens, while that task is open.
    @State private var opening: Ringer.Opened?
    @State private var filter = TaskList.Filter.all
    @State private var query = ""
    @State private var searching = false
    /// The spaces whose agents the user folded.
    @State private var foldedAgents: Set<String?> = []
    @FocusState private var searchFocused: Bool
    @AppStorage("animatesInterface") private var animates = true
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase

    private enum Panel: Hashable, Identifiable {
        case spaces, history(everywhere: Bool), drafts, device, pairings, profile(SessionRoute), start
        var id: Self { self }
    }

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
            .sheet(item: $panel) { sheet in
                switch sheet {
                case .spaces:
                    SpacePicker(list: list, selected: path.last.map { list.space(of: $0)?.id } ?? list.shownSpace?.id,
                                here: path.last?.id, choose: switchSpace, open: openShortcut)
                case .pairings: PairingPicker(phone: phone)
                case .device: deviceMenu
                case .history(let everywhere): history(everywhere: everywhere)
                case .drafts: drafts
                case .start: NewSession(list: list)
                case .profile(let route):
                    NavigationStack {
                        Group {
                            if let card = list.card(for: route) {
                                AgentCard(card: card, activity: list.activity(.card(card)))
                            } else {
                                AgentUnavailable()
                            }
                        }
                        .toolbar { Button("Done") { panel = nil } }
                    }
                    .presentationDetents([.fraction(0.76), .large])
                    .presentationDragIndicator(.visible)
                }
            }
            // Why: a sheet takes the tint of the view that presents it.
            .tint(Color(uiColor: Theme.Color.tint))
    }

    private func history(everywhere: Bool) -> some View {
        let groups = list.home(.all, matching: "", everywhere: everywhere).history
        return library("History", empty: groups.isEmpty ? "No History" : nil, systemImage: "clock") {
            taskSections(groups, history: true, named: everywhere)
        }
    }

    private var drafts: some View {
        let groups = list.drafts
        return library("Drafts", empty: list.draftCount == 0 ? "No Drafts" : nil, systemImage: "square.and.pencil") {
            ForEach(groups) { group in
                Section(group.space?.name ?? String(localized: "No Space")) {
                    ForEach(group.tasks, id: \.id) { task in
                        SessionLink(task: task, list: list) {
                            open(SessionRoute(.journal(task.id, task), in: list))
                        } detail: {
                            DraftDetail(task: task, list: list, showsText: true)
                        }
                    }
                }
                .listRowBackground(RowPane())
            }
            LeftoverDrafts(leftovers: list.notes.value.leftovers, list: list)
        }
    }

    private func library(
        _ title: LocalizedStringKey, empty: LocalizedStringKey?, systemImage: String, @ViewBuilder rows: () -> some View
    ) -> some View {
        NavigationStack {
            List(content: rows)
                .overlay {
                    if let empty {
                        if !list.loaded, list.failure == nil {
                            ProgressView()
                        } else if let failure = list.failure {
                            ContentUnavailableView("Couldn’t Load Tasks", systemImage: "exclamationmark.triangle", description: Text(failure))
                        } else if !list.incomplete {
                            ContentUnavailableView(empty, systemImage: systemImage)
                        }
                    }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) { incomplete }
                .scrollContentBackground(.hidden)
                .background(HomeBackground())
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { Button("Done") { panel = nil } }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private var incomplete: some View {
        if list.incomplete {
            HStack {
                Label("Incomplete list", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                Spacer()
                Button { Task { await list.load() } } label: {
                    Label("Retry", systemImage: "arrow.clockwise").frame(minHeight: 44).contentShape(.rect)
                }
            }
            .font(.subheadline)
            .padding(.horizontal, 20)
            .background(.bar)
        }
    }

    private func sessionList(_ home: TaskList.Home) -> some View {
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
                TaskDestination(route: route, list: list, origin: list.origin(of: route, in: path)?.name, opening: $opening,
                                frontmost: path.last == route && panel == nil, browse: { panel = .spaces })
                    .id(route)
                    .toolbar {
                        if multiple { ToolbarItem(placement: .secondaryAction) { pairingButton } }
                    }
            }
            .overlay {
                if !list.loaded {
                    ProgressView()
                } else if home.isEmpty && list.failure == nil && !list.incomplete {
                    Group {
                        if hasQuery {
                            ContentUnavailableView.search(text: query)
                        } else if filter != .all {
                            ContentUnavailableView {
                                switch filter {
                                case .drafts: Label("No Drafts", systemImage: "square.and.pencil")
                                case .followed: Label("No Followed Tasks", systemImage: "star")
                                default: Label("No Requests to Show", systemImage: "tray")
                                }
                            } description: {
                                if filter == .followed { Text("Swipe right or tap a star to follow. Notifications stay the same.") }
                            } actions: {
                                Button("All sessions") { filter = .all }
                            }
                        } else {
                            ContentUnavailableView("No Tasks", systemImage: "tray", description: Text("Share tasks from your computer or start one in Nirux Cloud."))
                        }
                    }
                    .allowsHitTesting(filter != .all)
                }
            }
    }

    private func navigation(_ home: TaskList.Home) -> some View {
        sessionList(home)
            // Why: VoiceOver reads this title on the Back button of a thread.
            .navigationTitle(list.shownSpace?.name ?? String(localized: "All Spaces"))
            .toolbar(.hidden, for: .navigationBar)
            .onChange(of: opened, initial: true) { _, ring in openRing(ring) }
            .onChange(of: path) {
                if let route = path.last { list.didOpen(route) }
                waitingStops.removeAll { $0.task.id == path.last?.id }
                if let task = opening?.task, !path.contains(where: { $0.id == task }) { opening = nil }
            }
            .onChange(of: list.startedTask, initial: true) { _, task in
                guard let task else { return }
                list.closeStart()
                if panel == .start { open(SessionRoute(id: task, in: list)) }
            }
            .onChange(of: list.tasks.map(\.id)) { _, ids in
                if let reviewing, !ids.contains(reviewing.task.id) { self.reviewing = nil }
            }
            .onChange(of: list.stops) { before, now in
                for (task, stop) in now where stop.state != .requested && (before[task]?.id != stop.id || before[task]?.state == .requested) {
                    tell(stop, of: task)
                }
            }
            .task(id: isCovered || showsStop) {
                holdsStops = true
                guard !isCovered, !showsStop, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
                holdsStops = false
                showWaitingStops()
            }
            .alert(stopTitle, isPresented: $showsStop) {} message: { Text(stopDetail) }
            .sheet(item: $reviewing) { reviewing in
                PermissionSheet(request: reviewing, list: list) {
                    self.reviewing = nil
                    open(SessionRoute(.journal(reviewing.task.id, reviewing.task), in: list))
                }
            }
    }

    private func openRing(_ ring: Ringer.Opened?) {
        guard let ring else { return }
        defer { opened = nil }
        guard list.notes.value.leadScopes?[ring.task] == nil else { return }
        panel = nil
        renaming = false
        // Keep the previous task and its draft one Back away.
        (reviewing, confirmingUnpair) = (nil, false)
        opening = ring
        let route = SessionRoute(id: ring.task, in: list)
        if path.last?.id == route.id, path.last?.visit != route.visit { path.removeLast() }
        if path.last?.id != route.id { path.append(route) }
    }

    private func sessions(_ home: TaskList.Home) -> some View {
        GeometryReader { screen in
            List {
                if !notices.isEmpty { Section { noticeRows } }
                let detailed = hasQuery || filter != .all
                if !detailed && !home.agents.isEmpty {
                    Section {
                        shelf(home, above: screen.size.height)
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(AgentPane(character: nil))
                    }
                }
                filters(home)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                if detailed && !home.agents.isEmpty { agents(home) }
                taskSections(home.groups, history: false)
                if !foldsHistory { taskSections(home.history, history: true) }
                LeftoverDrafts(leftovers: home.leftovers, list: list)
            }
            .transformEnvironment(\.defaultMinListRowHeight) { if typeSize.isAccessibilitySize { $0 = 44 } }
            .listSectionSpacing(Self.sectionSpacing)
            .contentMargins(.top, Self.topMargin, for: .scrollContent)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.immediately)
        }
        // Why: the keyboard of a search would leave no room for the agents.
        .ignoresSafeArea(.keyboard)
        // Why: the notice above says what is missing, and reading again wouldn't bring it back.
        .safeAreaInset(edge: .bottom, spacing: 0) { if list.awayMac == nil { incomplete } }
        .background(HomeBackground())
    }

    private static let sectionSpacing: CGFloat = 6
    private static let topMargin: CGFloat = 4

    /// What went wrong, or keeps this iPhone silent, above everything else.
    private var notices: [(text: String, symbol: String, warns: Bool)] {
        let warning = "exclamationmark.triangle"
        // Why: only a list that didn't read leaves all of it old; a journal that didn't says so itself.
        let old = list.listed < list.landed ? list.readAt : nil
        let read = old.map { " " + String(localized: "Last read \($0.formatted(.relative(presentation: .named))).") } ?? ""
        return [
            list.failure.map { ($0 + read, warning, true) },
            list.awayMac.map { away in
                let spare = list.spareMachine.map { " " + String(localized: "Tap + to start a session on \($0).") }
                return (away.notice + (spare ?? ""), "laptopcomputer.slash", false)
            },
            list.notes.failure.map { ($0, warning, true) },
            silence.map { ($0, "bell.slash", false) }
        ].compactMap(\.self)
    }

    private var noticeRows: some View {
        ForEach(notices, id: \.text) { notice in
            Label(notice.text, systemImage: notice.symbol)
                .foregroundStyle(notice.warns ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .padding(.horizontal, 20).padding(.vertical, 15)
                .modifier(ListRowHeight())
                .listRowInsets(EdgeInsets())
        }
    }

    /// The agents, compact when the first request would end below the screen under them. Only a tap folds them, for the space.
    @ViewBuilder private func shelf(_ home: TaskList.Home, above height: CGFloat) -> some View {
        let space = list.shownSpace?.id
        let shelf = { form in
            AgentShelf(agents: home.portraits, list: list, showsSpace: space == nil, moves: moves, form: form, fold: { folds in
                if folds { foldedAgents.insert(space) } else { foldedAgents.remove(space) }
            }, open: open, stop: stop)
        }
        // Why: no row is under 44 points, so more of them can't fit.
        if foldedAgents.contains(space) {
            shelf(.folded)
        } else if let opening = list.opening(of: home, limit: Int(height / 44)) {
            FirstScreen(height: height - Self.topMargin - Self.sectionSpacing) {
                ViewThatFits(in: .vertical) {
                    shelf(.full)
                    if home.portraits.count > 1 { shelf(.compact) }
                }
                VStack(alignment: .leading, spacing: Self.sectionSpacing) {
                    if !notices.isEmpty { VStack(alignment: .leading, spacing: 0) { noticeRows } }
                    filters(home)
                    let named = space == nil && home.groups.count > 1
                    ForEach(opening) { group in
                        VStack(alignment: .leading, spacing: 0) {
                            if named { spaceHeader(group) }
                            // Why: the gestures of a whole row would land on the agents.
                            ForEach(group.tasks, id: \.id) { task in
                                card(task, history: false, showsSpace: space == nil && !named).padding(SessionCard.margins)
                            }
                        }
                    }
                }
                .hidden()
            }
        } else {
            shelf(.full)
        }
    }

    private func agents(_ home: TaskList.Home) -> some View {
        Section {
            ForEach(home.agents, id: \.displayID) { agent in
                agentRow(agent)
                    .listRowInsets(EdgeInsets(top: 12, leading: 14, bottom: 12, trailing: 14))
                    .listRowBackground(AgentPane(character: agent.character))
                    .listRowSeparatorTint(.white.opacity(0.14))
                    .environment(\.colorScheme, .dark)
            }
        }
    }

    private var hasQuery: Bool { query.contains { !$0.isWhitespace } }
    private var foldsHistory: Bool { filter == .all && !hasQuery }

    private func taskSections(_ groups: [TaskList.Group], history: Bool, named: Bool = false) -> some View {
        let showsSpace = !named && (hasQuery || list.shownSpace == nil) && groups.count == 1
        return ForEach(groups) { group in
            Section {
                ForEach(group.tasks, id: \.id) { task in
                    SessionRow(card: card(task, history: history, showsSpace: showsSpace))
                        .padding(SessionCard.margins)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparatorTint(.secondary.opacity(0.2))
                }
            } header: {
                if named || ((hasQuery || list.shownSpace == nil) && groups.count > 1) {
                    spaceHeader(group).listRowInsets(EdgeInsets())
                }
                if history && !foldsHistory && group.id == groups.first?.id {
                    Text("History").font(.title2.bold()).foregroundStyle(Color.primary)
                }
            }
        }
    }

    private func spaceHeader(_ group: TaskList.Group) -> some View {
        Text(group.space?.name ?? String(localized: "No Space")).font(.headline).foregroundStyle(.primary)
            .padding(.horizontal, 20).padding(.vertical, 10)
    }

    private func card(_ task: NiruxCloud.TaskSummary, history: Bool, showsSpace: Bool) -> SessionCard {
        SessionCard(task: task, list: list, history: history, showsSpace: showsSpace,
                    open: { open(SessionRoute(id: task.id, in: list)) }, review: review, reply: reply, read: read)
    }

    private var moves: Bool {
        animates && !reduceMotion && phase == .active && path.isEmpty && panel == nil && reviewing == nil
    }

    private func filters(_ home: TaskList.Home) -> some View {
        ViewThatFits(in: .horizontal) {
            filters(home, named: true)
            filters(home, named: false)
        }
        .padding(.horizontal, 4)
        .modifier(ListRowHeight())
    }

    private func filters(_ home: TaskList.Home, named: Bool) -> some View {
        HStack {
            Menu {
                Picker("Show", selection: $filter) {
                    Text("All sessions").tag(TaskList.Filter.all)
                    Label("Needs You · \(home.requestCount)", systemImage: "bubble.left").tag(TaskList.Filter.needsYou)
                    Label("Following · \(home.newsCount) new", systemImage: "star").tag(TaskList.Filter.followed)
                    Label("Drafts", systemImage: "square.and.pencil").tag(TaskList.Filter.drafts)
                }
            } label: {
                HStack(spacing: 6) {
                    Text(filter.title).font(.title3.bold()).foregroundStyle(.primary)
                    Text(foldsHistory ? home.taskCount : home.count, format: .number).font(.subheadline.bold()).monospacedDigit().foregroundStyle(.secondary)
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold)).foregroundStyle(.tint)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Filter sessions and agents")
            Spacer()
            if foldsHistory && home.historyCount > 0 {
                Button { panel = .history(everywhere: false) } label: {
                    Group {
                        if named {
                            // Why: in a List, a label with room to spare still offers to break its title.
                            Label { Text("History").fixedSize() } icon: { Image(systemName: "clock.arrow.circlepath") }
                        } else {
                            Label("History", systemImage: "clock.arrow.circlepath").labelStyle(.iconOnly)
                        }
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(.rect)
                }
                .buttonStyle(.borderless)
                .font(.subheadline.weight(.medium))
                .accessibilityValue("\(home.historyCount)")
                .accessibilityShowsLargeContentViewer()
            }
        }
    }

    private func review(_ request: TaskRequest) {
        if request.canDecide(in: list) { reviewing = request }
    }

    private func reply(_ request: TaskRequest) {
        if let route = SessionRoute(request, writes: true, in: list) { open(route) }
    }

    private func read(_ request: TaskRequest) {
        if let route = SessionRoute(request, writes: false, in: list) { open(route) }
    }

    private struct StopNotice {
        let task: NiruxCloud.TaskSummary
        let stop: UUID
        let state: AgentStop.State
    }

    // Why: an alert doesn't open under a sheet, and another thread is no place for it.
    private var isCovered: Bool { !path.isEmpty || panel != nil || reviewing != nil || phone.notice != nil }

    private var stopTitle: String {
        stopped.count > 1 ? String(localized: "Stops to check") : stopped.first.map(title) ?? ""
    }

    private var stopDetail: String {
        stopped.count > 1 ? stopped.map { "\(title($0))\n\(detail($0))" }.joined(separator: "\n\n") : stopped.first.map(detail) ?? ""
    }

    private func title(_ notice: StopNotice) -> String { "\(notice.task.title) · \(notice.state.title)" }

    private func detail(_ notice: StopNotice) -> String {
        notice.state.detail(notice.task.title, answersHere: list.asksPermission(notice.task))
    }

    private func show(_ notices: [StopNotice]) {
        guard !notices.isEmpty else { return }
        stopped = notices
        // Why: iOS neither updates an open alert nor opens one while another closes.
        showsStop = true
    }

    /// As they stand now, without those whose agent moved on since.
    private func showWaitingStops() {
        show(waitingStops.compactMap { notice in
            guard list.stops[notice.task.id]?.id == notice.stop, let task = list.tasks.first(where: { $0.id == notice.task.id }),
                  let state = list.askedStop(task, evenRead: true), state != .stopped else { return nil }
            return StopNotice(task: task, stop: notice.stop, state: state)
        })
        waitingStops = []
    }

    /// The portrait shows a Stop that worked; anything else needs its reason, unless its own thread says it.
    private func tell(_ stop: AgentStop, of id: String) {
        guard path.last?.id != id, let task = list.tasks.first(where: { $0.id == id }) else { return }
        if stop.state == .stopped {
            return AccessibilityNotification.Announcement("\(task.title). \(stop.state.title)").post()
        }
        let notice = StopNotice(task: task, stop: stop.id, state: stop.state)
        if isCovered || showsStop || holdsStops { waitingStops.append(notice) } else { show([notice]) }
    }

    private func stop(_ agent: AgentRow, _ turn: NiruxCloud.DirectTurn) {
        guard let task = agent.task else { return }
        Task { await list.stopTurn(turn, in: task.id) }
    }

    private func agentRow(_ agent: AgentRow) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { open(SessionRoute(agent, in: list)) } label: {
                HStack {
                    AgentTitle(agent: agent, readOnly: agent.isLead && agent.task.flatMap { list.destination($0.id) } == nil,
                               activity: list.activity(agent),
                               step: agent.task.flatMap { list.digests[$0.id]?.steps.last }, animates: moves)
                    Spacer(minLength: 4)
                    if let stop = list.shownStop(agent) {
                        Label(stop.title, systemImage: stop.symbol).labelStyle(.iconOnly).font(.subheadline)
                    }
                    if let task = agent.task {
                        SessionMarks(list: list, task: task)
                    } else {
                        Image(systemName: "lock").accessibilityLabel("Profile only")
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if let task = agent.task {
                ForEach(list.requests(task)) { request in
                    RequestBody(request: request, list: list, review: review, reply: reply)
                }
            }
        }
        .swipeActions(edge: .leading) {
            if let task = agent.task { FollowButton(list: list, task: task) }
        }
        .contextMenu { AgentMenu(agent: agent, list: list, stop: stop) }
    }

    private var multiple: Bool { phone.pairings.saved.count > 1 }

    private var pairingButton: some View {
        Button { panel = .pairings } label: {
            Label(phone.pairings.label(for: pairing), systemImage: "server.rack")
                .lineLimit(1).truncationMode(.middle).font(.subheadline.weight(.medium))
        }
        .accessibilityLabel("Choose a Nirux")
        .accessibilityValue(pairing.address)
    }

    /// An agent opens on what it asks, else on its thread or profile.
    private func open(_ agent: AgentRow) {
        for request in agent.task.map(list.requests) ?? [] {
            if request.canDecide(in: list) { return reviewing = request }
            // Why: the reply's field would hide a message already started.
            let notes = list.notes.value, started = !notes.text(request.task.id).isEmpty || !notes.pictures(request.task.id).isEmpty
            if !started, let question = SessionRoute(request, writes: false, in: list) { return open(question) }
        }
        open(SessionRoute(agent, in: list))
    }

    private func open(_ route: SessionRoute) {
        searchFocused = false
        if route.cardSpace != nil {
            panel = .profile(route)
        } else {
            panel = nil
            path.append(route)
        }
    }

    private func switcher(_ selected: String?) -> some View {
        SpaceSwitcher(spaces: list.spaces, selected: selected) { panel = .spaces }
    }

    private func openShortcut(_ route: SessionRoute) {
        panel = nil
        searchFocused = false
        path = list.openShortcut(route, over: path)
    }

    private func switchSpace(_ id: String?) {
        panel = nil
        let destination = list.switchSpace(to: id, leaving: path.last)
        opening = nil
        resetSearch()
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
                    .padding(.leading, 12).frame(minHeight: 44)
                    .background(.quaternary, in: .capsule)
                    Button("Done", systemImage: "checkmark", action: resetSearch)
                } else {
                    switcher(list.shownSpace?.id)
                    Button("Search", systemImage: "magnifyingglass") {
                        filter = .all
                        searching = true
                    }
                    .glassEffect(in: .circle)
                    if let start = list.start { NewSessionButton(start: start) { panel = .start } }
                    Button("More", systemImage: "ellipsis") { panel = .device }
                        .glassEffect(in: .circle)
                }
            }
            .labelStyle(.tapTarget)
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }

    private func libraryRow(_ title: LocalizedStringKey, systemImage: String, count: Int, opens sheet: Panel) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading)) : AnyLayout(HStackLayout())
        return Button { panel = sheet } label: {
            layout {
                Label(title, systemImage: systemImage)
                if !typeSize.isAccessibilitySize { Spacer() }
                Group {
                    if count > 0 { Text(count, format: .number).monospacedDigit() }
                    if !typeSize.isAccessibilitySize { Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true) }
                }
                .foregroundStyle(Color(uiColor: .secondaryLabel))
            }
        }
    }

    private var deviceMenu: some View {
        NavigationStack {
            List {
                Section("Library") {
                    libraryRow("Drafts", systemImage: "square.and.pencil", count: list.draftCount, opens: .drafts)
                    libraryRow("History", systemImage: "clock.arrow.circlepath",
                               count: list.home(.all, matching: "", everywhere: true).historyCount, opens: .history(everywhere: true))
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        panel = nil
                        Task { await list.load() }
                    }
                }
                .labelStyle(.row)
                .listRowBackground(RowPane())
                Section("Connection") {
                    Label(pairing.name, systemImage: "server.rack").font(.headline)
                    if multiple { pairingButton }
                    Button("Add a Nirux", systemImage: "qrcode.viewfinder") {
                        panel = nil
                        phone.scan()
                    }
                    if list.screenGrant != nil {
                        Button("Remove Live Text Link", systemImage: "link.badge.minus") {
                            panel = nil
                            phone.removeLiveScreen()
                        }
                    }
                    Button("Rename This Nirux", systemImage: "pencil") {
                        name = pairing.name
                        renaming = true
                    }
                    Button(role: .destructive) { confirmingUnpair = true } label: {
                        Label("Unpair This iPhone", systemImage: "iphone.slash").labelStyle(.destructiveRow)
                    }
                }
                .labelStyle(.row)
                .listRowBackground(RowPane())
                Toggle("Animate the interface", systemImage: "figure.walk.motion", isOn: $animates)
                    .labelStyle(.row)
                    .listRowBackground(RowPane())
            }
            .scrollContentBackground(.hidden)
            .background(HomeBackground())
            .alert("Rename This Nirux", isPresented: $renaming) {
                TextField(pairing.address, text: $name)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    // Why: the failure shows in an alert under this sheet.
                    if !phone.rename(pairing.id, to: name) { panel = nil }
                }
            } message: {
                Text("Local name for \(pairing.address)")
            }
            .confirmationDialog("Unpair from \(pairing.address)?", isPresented: $confirmingUnpair, titleVisibility: .visible) {
                Button("Unpair", role: .destructive) {
                    panel = nil
                    Task { await phone.unpair(pairing) }
                }
            } message: {
                Text("Deletes this pairing’s drafts, photos, queued messages and follows from this iPhone. Pair again to reconnect.")
            }
            .navigationTitle("On this iPhone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { panel = nil } }
        }
        .presentationDetents([.fraction(0.82), .large])
        .presentationDragIndicator(.visible)
    }
}

private extension AwayMac {
    var notice: String {
        switch self {
        case .named(let name, let since):
            let time = since.formatted(
                Calendar.current.isDateInToday(since) ? .dateTime.hour().minute() : .dateTime.weekday().day().month().hour().minute()
            )
            return String(localized: "\(name) has been away since \(time). Its agents come back when it does.")
        case .unnamed:
            return String(localized: "The Mac that runs your agents is away. They come back when it does.")
        }
    }
}

private extension TaskList.Filter {
    var title: LocalizedStringKey {
        switch self {
        case .all: "Sessions"
        case .needsYou: "Needs You"
        case .followed: "Following"
        case .drafts: "Drafts"
        }
    }
}

/// The least height of a List row, for a copy of one measured outside its own.
private struct ListRowHeight: ViewModifier {
    @Environment(\.defaultMinListRowHeight) private var height

    func body(content: Content) -> some View { content.frame(minHeight: height) }
}

private struct AgentUnavailable: View {
    var body: some View {
        ContentUnavailableView("Agent Unavailable", systemImage: "person.crop.circle.badge.questionmark",
                               description: Text("See shared agents in Sessions."))
    }
}

private struct TaskDestination: View {
    let route: SessionRoute
    private var id: String { route.id }
    let list: TaskList
    let origin: String?
    @Binding var opening: Ringer.Opened?
    let frontmost: Bool
    let browse: () -> Void
    /// The loads started when this asked the list again.
    @State private var asked: Int?

    var body: some View {
        if !route.isCurrent(in: list) {
            ContentUnavailableView("Session no longer available", systemImage: "bubble.left.and.exclamationmark.bubble.right")
        } else if let binding = route.binding {
            if let task = list.task(for: binding), task.id == id {
                TaskView(task: task, list: list, opening: $opening, question: route.question(in: list), writes: route.writes,
                         origin: origin, frontmost: frontmost, browse: browse)
            } else {
                AgentUnavailable()
            }
        } else if let card = list.card(for: route) {
            AgentCard(card: card, activity: list.activity(.card(card)))
        } else if route.cardSpace != nil || (id.hasPrefix("agent:") && list.loaded) {
            AgentUnavailable()
        } else if let task = list.tasks.first(where: { $0.id == id && !$0.requiresLeadAccess }) {
            TaskView(task: task, list: list, opening: $opening, question: route.question(in: list), writes: route.writes,
                         origin: origin, frontmost: frontmost, browse: browse)
        } else if let asked, list.listed > asked {
            ContentUnavailableView("Task Unavailable", systemImage: "questionmark.circle", description: Text("It may have been removed."))
        } else if let asked, list.landed > asked {
            ContentUnavailableView {
                Label("Couldn’t Load Tasks", systemImage: "exclamationmark.triangle")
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
