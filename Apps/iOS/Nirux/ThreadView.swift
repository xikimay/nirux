import NiruxCore
import SwiftUI

struct ThreadTitle: View {
    let task: NiruxCloud.TaskSummary
    let activity: TaskList.Activity
    var replying = false
    var readOnly = false
    private var status: String { readOnly ? "Read-only" : activity.title }
    @Environment(\.dynamicTypeSize) private var size
    @AppStorage("animatesInterface") private var animates = true

    var body: some View {
        HStack(spacing: 8) {
            if task.role != nil {
                AgentBadge(
                    character: task.role?.character, state: activity.pose, side: 36,
                    moves: animates && !replying && !readOnly && (activity == .working || activity == .asking),
                    isLead: task.role?.kind == .lead
                )
                .padding(2)
                .background { AgentPane(character: task.role?.character).clipShape(.circle) }
                .accessibilityHidden(true)
            }
            VStack(alignment: task.role != nil ? .leading : .center, spacing: 1) {
                Text(task.title).font(.headline).truncationMode(.middle)
                let space = task.space?.name ?? "No Space"
                if size.isAccessibilitySize {
                    Text(space).font(.caption.weight(.semibold))
                } else {
                    HStack(spacing: 4) {
                        Image(systemName: task.owner == .mac ? "laptopcomputer" : "cloud")
                        Text(space).fontWeight(.semibold).layoutPriority(1)
                        Text("· \(task.agentName)")
                        if !replying {
                            Image(systemName: readOnly ? "lock" : activity.symbol)
                            Text(status)
                        }
                    }
                    .font(.caption)
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.55)
            .frame(maxHeight: replying ? 56 : 44)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(task.title), \(task.space?.name ?? "No Space"), \(task.agentName), \(task.owner == .mac ? "Mac" : "Cloud"), \(status)")
        .accessibilityAddTraits(.isHeader)
        .accessibilityShowsLargeContentViewer {
            VStack {
                Text(task.title)
                Text(task.space?.name ?? "No Space")
                Text(task.agentName)
            }
        }
    }
}

struct ThreadView: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let live: LiveTask
    let state: ThreadState
    @Bindable var navigation: ThreadNavigation
    let visit: UUID?
    var remembersPosition = true
    var recovered: ((TaskList.LocalMessage) -> Void)?
    var review: ((TaskRequest) -> Void)?
    private enum Extent { case fits, end, earlier }
    @State private var tracking = false
    @State private var deleting: TaskList.LocalMessage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let letters = list.notes.value.letters.filter { $0.task == task.id }
        let lines = live.history.lines(live.moments, including: letters)
        let reading = navigation.reading
        let readingVisit = remembersPosition ? visit : nil
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(lines) { line in
                    VStack(alignment: .leading, spacing: 10) { row(line) }
                        .padding(.horizontal, 20)
                        .padding(.top, line.id == lines.first?.id ? 16 : 0)
                        .padding(.bottom, line.id == lines.last?.id ? 16 : 0)
                        .background {
                            if let target = navigation.target, target.line == line.id, target.block == nil {
                                ThreadLocator(navigation: navigation, passage: target, last: line.id == lines.last?.id)
                            }
                        }
                        .onGeometryChange(for: CGFloat?.self) { proxy in
                            let frame = proxy.frame(in: .scrollView)
                            return frame.minY <= 18 && frame.maxY > 0 ? -frame.minY : nil
                        } action: { offset in
                            guard tracking, let offset, let visit = readingVisit, navigation.target == nil, navigation.reading != .latest else { return }
                            let mark = ThreadMark(line: line.id, offset: offset, through: live.journal.last?.seq ?? 0)
                            list.notes.readings.remember(mark, in: task.id, visit: visit)
                        }
                }
            }
            .scrollTargetLayout()
            .coordinateSpace(name: "Transcript")
        }
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(reading == .latest ? .bottom : .top, for: .initialOffset)
        .defaultScrollAnchor(reading == .latest ? .bottom : .top, for: .sizeChanges)
        .scrollPosition($navigation.position)
        .onAppear {
            if let visit = readingVisit, visit == list.notes.readings.visit(task.id), let mark = list.notes.readings.mark(task.id),
               lines.contains(where: { $0.id == mark.line }) {
                navigation.restore(mark, through: live.journal.last?.seq ?? 0)
            } else if let target = navigation.target {
                navigation.position.scrollTo(id: target.line, anchor: .top)
            }
            tracking = true
        }
        .onDisappear {
            tracking = false
            if navigation.reading != .latest { navigation.position = ScrollPosition(edge: .top) }
        }
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { navigation.movedByHand() }
        }
        .onScrollGeometryChange(for: Extent.self) { geometry in
            if geometry.contentSize.height <= geometry.containerSize.height { return .fits }
            return geometry.contentSize.height - geometry.visibleRect.maxY < 28 ? .end : .earlier
        } action: { _, extent in
            navigation.fits = extent == .fits
            guard navigation.target == nil || extent == .fits else { return }
            if extent != .earlier {
                navigation.reading = .latest
            } else if navigation.reading == .latest, navigation.position.isPositionedByUser {
                navigation.reading = .earlier
            }
        }
        .onChange(of: reading) {
            if tracking, navigation.reading == .latest { list.notes.readings.remember(nil, in: task.id, visit: readingVisit) }
        }
        .onChange(of: live.moments.last) {
            if navigation.reading == .latest { navigation.bottom() } else { navigation.reading = .newActivity }
        }
        .onChange(of: lines.last?.id) {
            if navigation.reading == .latest { navigation.bottom() }
        }
        .sheet(isPresented: $navigation.searching) {
            ThreadSearch(lines: lines, author: task.role != nil ? task.title : task.agentName) {
                navigation.searching = false
                navigation.go(to: $0)
            }
        }
        .overlay {
            if lines.isEmpty {
                ContentUnavailableView(
                    "Nothing Yet", systemImage: "text.bubble",
                    description: Text("What the agent says and does shows here as it happens.")
                )
            }
        }
        .background(scheme == .dark ? HomeBackground.night : Color(uiColor: .systemBackground))
        .confirmationDialog("Delete this declined message from this iPhone?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { message in
            Button("Delete from This iPhone", role: .destructive) {
                if message.task == task.id, live.history.deliveries[message.id] == nil {
                    _ = list.resolve(message, action: .delete)
                }
            }
        } message: { _ in
            Text("This removes the local text and any photos that aren’t used elsewhere.")
        }
    }

    private var waitingForMac: Bool {
        guard let seen = list.destination(task.id)?.seenAt,
              let at = try? Date(seen, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else { return true }
        return (list.readAt ?? .now).timeIntervalSince(at) > 30
    }

    private func delivery(_ line: ThreadHistory.Line) -> ThreadDelivery? {
        guard let id = line.message, let phase = line.phase else {
            let receipt = live.history.receipts[line.moment.id]
            if task.requiresLeadAccess, receipt == .missed { return .uncertain }
            return receipt.map(ThreadDelivery.reply)
        }
        guard recovered != nil else { return nil }
        let activation = list.notes.activation
        let cancel: (() -> Void)? = line.mine ? { if list.notes.isActive(activation) { list.cancelDirect(id) } } : nil
        let retry = { if list.notes.isActive(activation) { list.retryDirect(id) } }
        switch phase {
        case .local: return .pending(cancel: cancel)
        case .unconfirmed: return list.sendingDirect.contains(task.id) ? .pending(cancel: nil) : .uncertain
        case .cancelling:
            if case .retry(let reason) = list.directProblem(id) {
                return .failed(reason: reason, retry: retry)
            }
            return .cancelling
        case .failed(let reason): return .failed(reason: reason, retry: retry)
        case .recorded(.queued): return waitingForMac ? .deferred(cancel: cancel) : .queued(cancel: cancel)
        case .recorded(.claimed): return .claimed
        case .recorded(.delivered): return .delivered
        case .recorded(.active): return .active
        case .recorded(.cancelled): return .cancelled
        case .recorded(.refused): return .refused
        case .recorded(.uncertain): return .uncertain
        }
    }

    @ViewBuilder private func row(_ line: ThreadHistory.Line) -> some View {
        switch line.moment {
        case .said(_, .user, let text, let images):
            let declined = line.phase == .recorded(.refused) && line.message.map { live.history.deliveries[$0] == nil } == true
            if line.phase == .recorded(.cancelled), text.isEmpty, images.isEmpty {
                ThreadDelivery.cancelled.frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                VStack(alignment: .trailing, spacing: 0) {
                    ThreadReply(text: text, delivery: delivery(line)) {
                        ForEach(images, id: \.self) { id in
                            if line.phase != .local && !declined || list.notes.missing([id]).isEmpty {
                                ReplyPhoto(id: id, task: task.id, visit: visit, list: list)
                            }
                        }
                    }
                    if let recovered, declined, let id = line.message {
                        let message = list.localMessage(id, in: task.id)
                        if !list.notes.missing(images).isEmpty {
                            Label("A photo is missing on this iPhone.", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                        }
                        HStack(spacing: 16) {
                            Button("Save as Draft", systemImage: "square.and.pencil") {
                                if live.history.deliveries[id] == nil, list.resolve(message, action: .recover) { recovered(message) }
                            }
                            Button("Delete from This iPhone", systemImage: "trash", role: .destructive) { deleting = message }
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .font(.footnote.weight(.semibold))
                    }
                    if recovered != nil, line.phase == .local, let id = line.message {
                        switch list.directProblem(id) {
                        case .held(let reason):
                            Label(reason, systemImage: "exclamationmark.triangle").font(.footnote)
                        case .retry(let reason):
                            let activation = list.notes.activation
                            ThreadDelivery.failed(reason: reason, retry: {
                                if list.notes.isActive(activation) { list.retryDirect(id) }
                            })
                        case nil: EmptyView()
                        }
                    }
                }
            }
        case .said(let seq, .agent, let text, let images):
            ThreadMessage(
                author: task.role != nil ? task.title : task.agentName, text: text,
                question: state.question.flatMap { live.history.questions[$0.id] } == seq,
                latest: seq == live.history.latestReply, line: line.id
            )
            .environment(navigation)
            ForEach(images, id: \.self) { id in
                ReplyPhoto(id: id, task: task.id, visit: visit, list: list)
            }
        case .run(_, let steps, let skipped):
            StepRun(steps: steps, skipped: skipped)
        case .asked(let seq, let wait, let tool, let summary, let allowed):
            let open = live.digest.current.first { $0.id == wait && $0.opened == seq }
            PermissionCard(
                tool: tool, summary: summary, allowed: allowed,
                request: open.map { TaskRequest(task: task, wait: $0, visit: visit) }, list: list, review: review
            )
        }
    }
}

private struct StepRun: View {
    let steps: [NiruxCloud.Step]
    let skipped: Int
    @State private var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { open.toggle() } label: {
                HStack(spacing: 10) {
                    Image(systemName: "terminal").accessibilityHidden(true)
                    let count = steps.count + skipped
                    Text(count == 1 ? "1 step" : "\(count) steps").fontWeight(.medium)
                    Spacer()
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.caption.bold()).accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue(open ? "Expanded" : "Collapsed")
            if open {
                if skipped > 0 { Text("\(skipped) earlier steps not sent") }
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    Label {
                        if case .tool(let name, let target) = step {
                            Text(name + (target.isEmpty ? "" : " " + target)).font(.footnote.monospaced())
                        } else {
                            Text(step.shown)
                        }
                    } icon: { Image(systemName: step.symbol) }
                    .textSelection(.enabled)
                }
            }
        }
        .font(.subheadline)
        .foregroundStyle(Color.primary.opacity(0.75))
        .padding(.horizontal, 14)
        .padding(.bottom, open ? 14 : 0)
        .background(.fill.quaternary, in: .rect(cornerRadius: 14))
    }
}
