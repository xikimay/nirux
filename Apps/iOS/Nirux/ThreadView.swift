import NiruxCore
import SwiftUI

struct ThreadTitle: View {
    let task: NiruxCloud.TaskSummary
    let activity: TaskList.Activity
    var readOnly = false
    private var status: String { readOnly && activity != .away ? String(localized: "Read-only") : activity.title(of: task) }
    @AppStorage("animatesInterface") private var animates = true

    var body: some View {
        HStack(spacing: 8) {
            if task.role != nil {
                AgentBadge(
                    character: task.role?.character, state: activity.pose, side: 36,
                    moves: animates && !readOnly && (activity == .working || activity == .asking),
                    isLead: task.role?.kind == .lead
                )
                .padding(2)
                .background { AgentPane(character: task.role?.character).clipShape(.circle) }
                .opacity(activity.opacity)
                .accessibilityHidden(true)
            }
            VStack(alignment: task.role != nil ? .leading : .center, spacing: 1) {
                Text(task.title).font(.headline).truncationMode(.middle)
                HStack(spacing: 4) {
                    if readOnly { Image(systemName: "lock") }
                    let machine = task.owner == .cloud ? task.machine?.name : nil
                    let away = activity == .away ? activity.title(of: task) : nil
                    Text([task.space?.name ?? String(localized: "No Space"), machine, away].compactMap(\.self).joined(separator: " · "))
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.xxLarge)
            .frame(maxHeight: 44)
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(task.title), \(task.space?.name ?? String(localized: "No Space")), \(task.agentName), \(task.owner == .mac ? "Mac" : task.machine?.name ?? "Cloud"), \(status)")
        .accessibilityAddTraits(.isHeader)
        .accessibilityShowsLargeContentViewer {
            VStack {
                Text(task.title)
                Text(task.space?.name ?? String(localized: "No Space"))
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
    let scope: ScreenFeed.Scope?
    var recovered: ((TaskList.LocalMessage) -> Void)?
    var review: ((TaskRequest) -> Void)?
    private enum Extent { case fits, end, earlier }
    @State private var tracking = false
    @State private var deleting: TaskList.LocalMessage?

    var body: some View {
        let letters = list.notes.value.letters.filter { $0.task == task.id }
        let lines = live.history.lines(live.moments, including: letters)
        let reading = navigation.reading
        let readingVisit = visit
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(lines) { line in
                    VStack(alignment: .leading, spacing: 10) { row(line) }
                        .padding(.horizontal, 20)
                        .padding(.top, line.id == lines.first?.id ? 16 : 0)
                        .background {
                            if let target = navigation.target, target.line == line.id, target.block == nil {
                                let last = line.id == lines.last?.id && live.screen.preview(for: scope, journal: live.journal) == nil
                                ThreadLocator(navigation: navigation, passage: target, last: last)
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
                if let scope {
                    ThreadScreenView(live: live, scope: scope, author: task.role != nil ? task.title : task.agentName)
                        .padding(.top, lines.isEmpty ? 16 : 0)
                }
            }
            .scrollTargetLayout()
            .coordinateSpace(name: "Transcript")
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(reading == .latest ? .bottom : .top, for: .initialOffset)
        .defaultScrollAnchor(reading == .latest ? .bottom : .top, for: .sizeChanges)
        .scrollPosition($navigation.position)
        .onAppear {
            if navigation.target == nil, let visit = readingVisit, visit == list.notes.readings.visit(task.id), let mark = list.notes.readings.mark(task.id),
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
            if lines.isEmpty && live.screen.preview(for: scope, journal: live.journal) == nil {
                ContentUnavailableView(
                    "Nothing Yet", systemImage: "text.bubble",
                    description: Text("Live updates from the agent appear here.")
                )
            }
        }
        .background { HomeBackground() }
        .confirmationDialog("Delete this declined message from this iPhone?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible, presenting: deleting) { message in
            Button("Delete from This iPhone", role: .destructive) {
                if message.task == task.id, live.history.deliveries[message.id] == nil {
                    _ = list.resolve(message, action: .delete)
                }
            }
        } message: { _ in
            Text("Deletes local text and photos unused elsewhere.")
        }
    }

    private var waitingForMac: Bool {
        guard task.owner == .mac else { return false }
        guard let seen = list.destination(task.id)?.seenAt,
              let at = try? Date(seen, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) else { return true }
        return (list.readAt ?? .now).timeIntervalSince(at) > 30
    }

    private func delivery(_ line: ThreadHistory.Line) -> ThreadDelivery? {
        guard let id = line.message, let phase = line.phase else {
            let receipt = live.history.receipts[line.moment.id]
            if task.requiresLeadAccess, receipt == .missed { return .uncertain(nil) }
            return receipt.map(ThreadDelivery.reply)
        }
        guard recovered != nil else { return nil }
        let activation = list.notes.activation
        let cancel: (() -> Void)? = line.mine ? { if list.notes.isActive(activation) { list.cancelDirect(id) } } : nil
        let retry = { if list.notes.isActive(activation) { list.retryDirect(id) } }
        switch phase {
        case .local: return .pending(cancel: cancel)
        case .unconfirmed: return list.sendingDirect[task.id] != nil ? .pending(cancel: nil) : .uncertain(nil)
        case .cancelling:
            if case .retry(let reason) = list.directProblem(id) {
                return .failed(reason: reason, retry: retry)
            }
            return .cancelling
        case .failed(let reason): return .failed(reason: reason, retry: retry)
        case .recorded(.queued): return waitingForMac ? .deferred(cancel: cancel) : .queued(live.history.reasons[id], cancel: cancel)
        case .recorded(.claimed): return .claimed
        case .recorded(.delivered): return .delivered
        case .recorded(.active): return .active
        case .recorded(.cancelled): return .cancelled
        case .recorded(.refused): return .refused(live.history.reasons[id])
        case .recorded(.uncertain): return .uncertain(live.history.reasons[id])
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
                    ThreadReply(text: text, hasPhotos: !images.isEmpty, delivery: delivery(line)) {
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
                                .labelStyle(.tapTarget)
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
                question: state.question.flatMap { live.history.sequence(for: $0) } == seq,
                answered: live.history.answered.contains(seq),
                line: line.id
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
        case .stayed(_, let reason):
            Label("The session couldn’t go back to the Mac: \(reason)", systemImage: "exclamationmark.triangle").font(.footnote)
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
