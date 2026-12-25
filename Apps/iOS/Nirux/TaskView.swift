import NiruxCore
import SwiftUI

/// A task as it goes, read live: what was said, the agent's steps and what
/// it asks; below, a composer to answer it or to say more.
struct TaskView: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    /// The space Back returns to, when it isn't this thread's.
    let origin: String?
    let browse: () -> Void
    @State private var live: LiveTask
    @State private var navigation: ThreadNavigation
    @State private var visit: UUID?
    @State private var preparations: [String?: ReplyPhotos.Preparation] = [:]
    @State private var selection: ThreadState.Input?
    @State private var sending = false
    @State private var stopFailure: String?
    @State private var failed: ThreadSubmission?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingStop = false
    @State private var showingDrafts = false
    @State private var editing: TaskList.LocalMessage?
    @State private var reviewing: TaskRequest?
    /// The ring tapped, whose wait shows once the journal has it: the task on screen takes it.
    @Binding var opening: Ringer.Opened?
    /// Whether this is the task on screen: a task twice in the stack opens a ring's wait once.
    @State private var visible = false
    @State private var covered = false
    @State private var unlocked = false
    let frontmost: Bool
    @Environment(\.scenePhase) private var phase

    init(task: NiruxCloud.TaskSummary, list: TaskList, opening: Binding<Ringer.Opened?>,
         question: NiruxCloud.Wait?, writes: Bool, origin: String?, frontmost: Bool, browse: @escaping () -> Void) {
        self.origin = origin
        self.frontmost = frontmost
        self.browse = browse
        self.task = task
        self.list = list
        let live = LiveTask(id: task.id, journal: list.journal(of: task))
        _live = State(initialValue: live)
        _visit = State(initialValue: list.notes.readings.visit(task.id))
        let navigation = ThreadNavigation(restoring: list.notes.readings.mark(task.id) != nil)
        if let question {
            _selection = State(initialValue: .reply(question))
            navigation.focusComposer = writes
            if let sequence = live.history.sequence(for: question) { navigation.go(to: sequence) }
        } else if let drafted = list.draftedQuestion(in: task.id) {
            _selection = State(initialValue: .reply(drafted))
        }
        _navigation = State(initialValue: navigation)
        _opening = opening
    }

    private var leadReadOnly: Bool { task.requiresLeadAccess && list.destination(task.id) == nil }

    private var state: ThreadState {
        let status = live.status ?? TaskList.status(task)
        return ThreadState(
            owner: task.owner, status: status, waits: task.requiresLeadAccess
                ? live.digest.current.filter { ($0 == live.digest.question && list.destination(task.id) != nil) || $0.answered } : live.digest.current,
            target: list.destination(task.id), selection: selection, dialogOnMac: live.hasTerminalDialog(in: list),
            isAway: list.isAway(task), closing: task.closing(live.digest, status: status), suggests: { list.suggests($0, in: task) }
        ) {
            list.isAnswered($0, in: task)
        }
    }

    private var drafts: [String?] {
        let saved = list.notes.value
        var waits = Set<String?>(saved.draftReplies(task.id))
        if !saved.text(task.id).isEmpty || !saved.pictures(task.id).isEmpty { waits.insert(nil) }
        if state.input != .readOnly, !state.dialogOnMac { waits.remove(state.reply?.id) }
        return waits.sorted { ($0 ?? "") < ($1 ?? "") }
    }

    private var screenScope: ScreenFeed.Scope? {
        guard visible, frontmost, unlocked, phase == .active, !covered, !navigation.searching, !showingDrafts,
              reviewing == nil, live.trouble == nil, (live.status ?? TaskList.status(task)) == .working else { return nil }
        return list.screenScope(for: task, visit: visit)
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            Divider()
            ThreadView(task: task, list: list, live: live, state: state, navigation: navigation, visit: visit, scope: screenScope,
                       recovered: openRecovered, review: reviewPermission)
                .environment(\.allowsQuotes, state.available && !sending && editing == nil)
                .onChange(of: navigation.citedPassage) {
                    if let passage = navigation.citedPassage {
                        navigation.citedPassage = nil
                        quote(passage)
                    }
                }
            if let editing, editing.task == task.id, list.recovered(editing) != nil {
                RecoveredEditor(message: editing, list: list, live: live) { self.editing = nil }
                    .id(editing.id)
                    .layoutPriority(1)
            } else {
                composer.layoutPriority(1)
            }
        }
        .onChange(of: selection, initial: true) { list.remember(selection, in: task.id) }
        .modifier(BarMotion(shown: stopBar.map(\.state)))
        .modifier(BarMotion(shown: moveBar.map(\.move)))
        .onChange(of: Field(owner: task.owner, input: state.input)) { old, new in
            guard old.owner != new.owner else { return }
            let saved = list.notes.value
            selection = old.input.kept(by: new.owner) { !saved.text(task.id, wait: $0).isEmpty || !saved.pictures(task.id, wait: $0).isEmpty }
        }
        .task(id: live.workSequence) { await readTurn() }
        .task(id: live.moveSequence) {
            if live.moveSequence != nil { await Task { await list.load() }.value }
        }
        .navigationTitle(task.space?.name ?? task.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbarBackground(HomeBackground.top(scheme), for: .navigationBar)
        .toolbar {
            if let origin {
                // Why: iOS hides the title of its Back button, which keeps the swipe and what VoiceOver reads.
                ToolbarItem(placement: .topBarLeading) {
                    WidthLimit(width: 110) { Text(origin).lineLimit(1).accessibilityHidden(true) }
                        .foregroundStyle(.tint)
                        .contentShape(.rect)
                        .onTapGesture { dismiss() }
                }
                .sharedBackgroundVisibility(.hidden)
            }
            ToolbarItem(placement: .principal) {
                Button(action: browse) {
                    ThreadTitle(task: task, activity: state.activity, readOnly: leadReadOnly)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Show spaces and recent sessions")
            }
            ToolbarItem(placement: .topBarTrailing) { actions }
        }
        .toolbarVisibility(.hidden, for: .tabBar)
    }

    @ViewBuilder private var actions: some View {
        let canStop = task.owner == .cloud && (live.status ?? TaskList.status(task)) == .working
        Menu("Session options", systemImage: "ellipsis") {
            ThreadActions(navigation: navigation, latestReply: live.history.latestReply)
            Button("Spaces", systemImage: "square.stack.3d.up", action: browse)
            Section {
                if let question = live.digest.question, !list.isAnswered(question, in: task), state.activity != .stopped, !leadReadOnly {
                    let hidden = list.isHidden(question, in: task)
                    Button {
                        list.setHidden(!hidden, for: question, in: task)
                        if !hidden, selection == .reply(question) { selection = nil }
                    } label: {
                        Label(hidden ? "Show request again on this iPhone" : "Hide request on this iPhone",
                              systemImage: hidden ? "arrow.uturn.backward" : "eye.slash")
                    }
                    .disabled(sending || list.isAnswering(question, in: task))
                }
                if hasDrafts {
                    Button("Drafts", systemImage: "square.and.pencil") { showingDrafts = true }
                }
                FollowButton(list: list, task: task)
                if canStop {
                    Button("Stop", systemImage: "stop.fill", role: .destructive) { confirmingStop = true }
                }
            }
        }
    }

    private var current: Bool {
        list.readableTask(task, visit: visit) != nil
    }

    var body: some View {
        if current {
            session
        } else {
            ContentUnavailableView("Session no longer available", systemImage: "bubble.left.and.exclamationmark.bubble.right")
        }
    }

    private var session: some View {
        let activation = list.notes.activation
        return conversation
            .onPreferenceChange(ThreadCovered.self) { covered = $0 }
            .onChange(of: screenScope, initial: true) {
                live.screen.watch(screenScope, task: task, list: list)
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
                unlocked = false
                live.screen.stop()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                unlocked = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                unlocked = false
                live.screen.stop()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                unlocked = UIApplication.shared.isProtectedDataAvailable
            }
            .task(id: task.requiresLeadAccess && phase != .active ? nil : activation) {
                guard current, !task.requiresLeadAccess || phase == .active else { return }
                await live.follow(through: list, activation: activation)
            }
            .onChange(of: navigation.reading) { markRead() }
            .onChange(of: live.digest, initial: true) { review() }
            .onChange(of: opening) { review() }
            .onChange(of: visible) { review() }
            .onAppear {
                unlocked = UIApplication.shared.isProtectedDataAvailable
                visible = true
                markRead()
            }
            .onChange(of: list.journal(of: task).last?.seq) {
                if current { live.take(list.journal(of: task)) }
            }
            .onChange(of: live.journal.last?.seq) {
                guard current else { return }
                markRead()
                reconcile()
                list.takeJournal(live.journal, for: task.id, visit: list.visits[task.id])
            }
            .onChange(of: phase) { markRead() }
            .onChange(of: list.notes.value.follows(task.id)) { markRead() }
            .sheet(isPresented: $showingDrafts, onDismiss: review) {
                draftList
            }
            .sheet(item: $reviewing) { PermissionSheet(request: $0, list: list) }
            // Why: a task pushed over this one (a ring tapped) shows, not this one's sheet.
            .onDisappear {
                live.screen.stop()
                (reviewing, confirmingStop, showingDrafts, visible) = (nil, false, false, false)
            }
            .confirmationDialog("Stop “\(task.title)”?", isPresented: $confirmingStop, titleVisibility: .visible) {
                Button("Stop", role: .destructive) {
                    Task {
                        guard list.notes.isActive(activation) else { return }
                        let result = await list.send(.stop, to: task, key: UUID())
                        if list.notes.isActive(activation) { stopFailure = result }
                    }
                }
            } message: {
                Text(task.stopWarning)
            }
    }

    private var recovered: [PhoneNotes.RecoveredDraft] {
        list.notes.value.recoveredDrafts.filter { $0.task == task.id }
    }

    private var hasDrafts: Bool { !drafts.isEmpty || !recovered.isEmpty }

    private func openRecovered(_ message: TaskList.LocalMessage) {
        guard message.task == task.id, list.recovered(message) != nil else { return }
        if editing == nil, !sending, state.activity != .asking, state.available, state.reply == nil, list.recoveredTarget(message) != nil,
           list.notes.value.text(task.id).isEmpty, list.notes.value.pictures(task.id).isEmpty, preparations[nil]?.loading != true {
            editing = message
        } else {
            showingDrafts = true
        }
    }

    private var draftList: some View {
        let activation = list.notes.activation
        return NavigationStack {
            List {
                if !recovered.isEmpty {
                    Section("Recovered messages") {
                        ForEach(recovered) { draft in
                            let message = list.localMessage(draft.id, in: task.id)
                            Button {
                                guard list.recovered(message) != nil else { return }
                                editing = message
                                showingDrafts = false
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(draft.text.isEmpty ? String(localized: "Message") : draft.text).foregroundStyle(.primary).lineLimit(3)
                                        if !draft.images.isEmpty {
                                            Label("\(draft.images.count)", systemImage: "photo").font(.subheadline)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "square.and.pencil").accessibilityLabel("Edit draft")
                                }
                            }
                            .disabled(sending)
                        }
                    }
                }
                ForEach(drafts, id: \.self) { wait in
                    VStack(alignment: .leading) {
                        Text(wait == nil ? "Message" : "Reply").font(.headline)
                        let (quote, text) = ThreadQuote.split(list.notes.value.text(task.id, wait: wait))
                        if let quote { Text(quote).font(.subheadline).foregroundStyle(.secondary) }
                        Text(text).textSelection(.enabled)
                        ReplyPhotoPreviews(photos: attachments(wait))
                    }
                    .swipeActions {
                        Button("Delete Draft", role: .destructive) {
                            guard current, list.notes.isActive(activation) else { return }
                            list.notes.value.edit("", in: task.id, wait: wait)
                            attachments(wait).wrappedValue = ReplyPhotos()
                            if !hasDrafts { showingDrafts = false }
                        }
                        .disabled(preparations[wait]?.loading == true)
                    }
                }
            }
            .navigationTitle("Drafts")
            .toolbar { Button("Done") { showingDrafts = false } }
        }
    }

    private func markRead() {
        guard visible, current, navigation.reading == .latest, phase == .active, let seq = live.journal.last?.seq else { return }
        list.notes.value.read(task.id, through: seq)
    }

    /// Takes a ring of this task once the journal has its wait, showing the wait while it waits.
    private func review() {
        guard visible, current, let ring = opening, ring.task == task.id else { return }
        guard !task.requiresLeadAccess else { return opening = nil }
        if showingDrafts { return showingDrafts = false }
        guard let wait = ring.review else { return opening = nil }
        guard let found = live.digest.current.first(where: { $0.id == wait }) else { return }
        opening = nil
        if case .permission = found.ask, !list.isAnswered(found, in: task),
           ring.opened == nil || ring.opened == found.opened {
            reviewing = TaskRequest(task: task, wait: found, visit: visit)
        }
    }

    private func reviewPermission(_ request: TaskRequest) {
        if request.canDecide(in: list) { reviewing = request }
    }

    private func attachments(_ wait: String?) -> Binding<ReplyPhotos> {
        list.notes.draftPhotos(task.id, visit: visit, wait: wait, preparing: $preparations[wait])
    }

    private func availability(_ wait: NiruxCloud.Wait) -> ReplyAvailability {
        TaskRequest(task: task, wait: wait, visit: visit).availability(in: list)
    }

    private func quote(_ passage: String) {
        let state = state
        guard current, visible, state.available, !sending, editing == nil,
              let citation = ThreadQuote(passage) else { return }
        let text = list.notes.draftText(task.id, visit: visit, wait: state.reply?.id)
        selection = state.input
        text.wrappedValue = citation.adding(to: text.wrappedValue)
        navigation.focusComposer = true
    }

    private var composer: some View {
        let state = state
        let wait = state.reply?.id
        let draft = list.notes.draftText(task.id, visit: visit, wait: wait)
        let pictures = attachments(wait)
        let question = state.reply.flatMap { live.history.sequence(for: $0) }
        let notice = state.reply.flatMap { availability($0).notice }
        let activation = list.notes.activation
        let problems = [
            stopFailure, list.notes.sendFailure(in: task.id, to: state.reply), list.notes.failure,
            live.trouble.map { String(localized: "Not live: \($0)") }
        ].compactMap(\.self)
        let submit = { send(state.input, draft: draft, photos: pictures, activation: activation) }
        let action: ThreadComposerAction
        if sending { action = .sending }
        else if list.isMoving(task.id) { action = .held }
        else if case .direct(let address) = state.input, address.mode == .resume { action = .resumeAndSend(submit) }
        else { action = .send(submit) }
        return ThreadComposer(
            state: state, destination: [task.space?.name, task.title, task.role == nil ? task.agentName : nil].compactMap { $0 }.joined(separator: " · "),
            leadReadOnly: leadReadOnly, navigation: navigation, notice: sending ? nil : notice, stop: stopBar, move: moveBar,
            note: problems.isEmpty ? nil : problems.joined(separator: "\n"),
            draft: draft, photos: pictures,
            choose: {
                selection = $0
                stopFailure = nil
            },
            viewQuestion: question.map { seq in { navigation.go(to: seq) } },
            action: action
        ) {
            ReplyPhotoPicker(photos: pictures, support: .check(list.link), notes: list.notes, activation: activation, shown: !state.dialogOnMac) {
                selection = state.input
            }
        }
    }

    /// The list is read every 10 s: until then it names no turn, or the one before.
    private func readTurn() async {
        guard live.workSequence != nil else { return }
        // Why: a load cut short by the next status would also have cut the regular one.
        await Task { await list.load() }.value
        try? await Task.sleep(for: .seconds(2))
        if !Task.isCancelled { await Task { await list.load() }.value }
    }

    private var moveBar: MoveBar? {
        list.moveOffer(task).map { offer in
            MoveBar(offer: offer, move: list.moves[task.id]) { machine in Task { await list.move(task, to: machine) } }
        }
    }

    private var stopBar: StopBar? {
        let status = live.status ?? TaskList.status(task)
        let offer = list.stopOffer(task.id, status: status, history: live.history)
        let stop = list.stopState(in: task.id, status: status, history: live.history)
        guard offer != nil || stop != nil else { return nil }
        return StopBar(agent: task.role == nil ? task.agentName : task.title, state: stop, answersHere: list.asksPermission(task),
                       action: offer.map { offer in { _ = Task { await list.stopTurn(offer, in: task.id) } } })
    }

    private func send(_ input: ThreadState.Input, draft: Binding<String>, photos: Binding<ReplyPhotos>, activation: UUID?) {
        guard current, list.notes.isActive(activation), !sending, state.available, input == state.input,
              photos.wrappedValue.canSend(draft.wrappedValue) else { return }
        let target: TaskList.ReplyTarget
        switch input {
        case .reply(let wait):
            guard availability(wait) == .open else { return }
            target = .wait(wait)
        case .message: target = .message
        case .direct(let address):
            let message = NiruxCloud.DirectMessage(
                id: UUID(), to: address, text: draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines),
                images: photos.wrappedValue.pictures.map(\.id)
            )
            stopFailure = nil
            if list.enqueue(message, in: task.id) == nil { photos.wrappedValue = ReplyPhotos() }
            return
        case .readOnly: return
        }
        let pictures = photos.wrappedValue.pictures
        let submission = ThreadSubmission(
            after: live.journal.last?.seq ?? 0, wait: state.reply?.id, text: draft.wrappedValue, images: pictures.map(\.id)
        )
        selection = input
        sending = true
        stopFailure = nil
        failed = nil
        Task {
            guard current, list.notes.isActive(activation) else { return }
            let failure = await list.reply(submission.message, pictures: pictures, to: task, target: target) {
                guard current else { return [] }
                if case .wait(let wait) = target, availability(wait) != .open { return [] }
                return live.digest.current
            }
            guard current, list.notes.isActive(activation) else { return }
            if failure == nil {
                if let wait = submission.wait {
                    list.notes.clearSubmitted(submission, in: task.id)
                    preparations[wait] = nil
                } else {
                    if draft.wrappedValue.hasPrefix(submission.text) { draft.wrappedValue.removeFirst(submission.text.count) }
                    if photos.wrappedValue.pictures.map(\.id) == submission.images { photos.wrappedValue = ReplyPhotos() }
                }
                if selection == input && draft.wrappedValue.isEmpty { selection = nil }
                if navigation.reading == .latest { navigation.bottom() }
            } else {
                failed = submission
                reconcile()
            }
            sending = false
        }
    }

    private func reconcile() {
        guard let failed, failed.recorded(in: live.journal) else { return }
        list.notes.clearSubmitted(failed, in: task.id)
        self.failed = nil
    }
}

/// Where the words being written go.
private struct Field: Equatable {
    let owner: NiruxCloud.Side
    let input: ThreadState.Input
}

struct PermissionCard: View {
    let tool: String
    let summary: String
    let allowed: Bool?
    let request: TaskRequest?
    let list: TaskList
    let review: ((TaskRequest) -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Request to use \(tool)", systemImage: "hand.raised").font(.subheadline.weight(.semibold))
            Text(summary).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(8).textSelection(.enabled)
            switch (allowed, request) {
            case (true?, _): Label("Allowed", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.green)
            case (false?, _): Label("Denied", systemImage: "xmark.circle").font(.footnote).foregroundStyle(.red)
            case (nil, let request?) where list.isAnswered(request.wait, in: request.task):
                Label("Answer received. Waiting for the agent to read it.", systemImage: "checkmark.circle").font(.footnote).foregroundStyle(.secondary)
            case (nil, _?) where review == nil:
                Label("Review in the session", systemImage: "hand.raised").font(.footnote)
            case (nil, let request?):
                Button("Review permission", systemImage: "hand.raised") { review?(request) }
                    .buttonStyle(.glass)
                    .disabled(!request.canDecide(in: list))
                if let refusal = list.refusal(request.wait, in: request.task) {
                    Text(refusal).font(.footnote).foregroundStyle(.orange)
                }
            case (nil, nil): Label("Ended without an answer", systemImage: "minus.circle").font(.footnote).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.fill.quaternary, in: .rect(cornerRadius: 16))
    }
}

/// Why: a toolbar squeezes a flexible frame to its smallest size, so this asks for its content's width up to a limit.
private struct WidthLimit: Layout {
    let width: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let ideal = subviews.first?.sizeThatFits(.unspecified) ?? .zero
        return CGSize(width: min(ideal.width, width), height: ideal.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}
