import NiruxCore
import SwiftUI

struct ThreadTitle: View {
    let task: NiruxCloud.TaskSummary
    let activity: TaskList.Activity
    let readOnly: Bool
    private var status: String { readOnly ? "Read-only" : activity.title }
    @AppStorage("animatesInterface") private var animates = true

    var body: some View {
        HStack(spacing: 8) {
            if task.role != nil {
                AgentBadge(
                    character: task.role?.character, state: activity.pose, side: 36,
                    moves: animates && (activity == .working || activity == .asking), isLead: task.role?.kind == .lead
                )
                .padding(2)
                .background { AgentPane(character: task.role?.character).clipShape(.circle) }
                .accessibilityHidden(true)
            }
            VStack(alignment: task.role != nil ? .leading : .center, spacing: 1) {
                Text(task.role?.kind == .lead ? "Lead · " + (task.space?.name ?? "") : task.title).font(.headline)
                HStack(spacing: 4) {
                    Image(systemName: task.owner == .mac ? "laptopcomputer" : "cloud")
                    Text("\(task.owner == .mac ? "Mac" : "Cloud") · \(status)").fontWeight(.medium)
                }
                .font(.caption)
                .foregroundStyle(.primary)
            }
            .lineLimit(1)
            .dynamicTypeSize(...DynamicTypeSize.large)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(task.title), \(TaskTitle.line(task, status: nil)), \(status)")
        .accessibilityAddTraits(.isHeader)
    }
}

enum ThreadReading { case latest, earlier, newActivity }

struct ThreadView: View {
    let task: NiruxCloud.TaskSummary
    let list: TaskList
    let live: LiveTask
    let state: ThreadState
    @Binding var reading: ThreadReading
    @Binding var position: ScrollPosition
    let recovered: (TaskList.LocalMessage) -> Void
    let review: (NiruxCloud.Wait) -> Void
    @State private var deleting: TaskList.LocalMessage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let letters = list.notes.value.letters.filter { $0.task == task.id }
        let lines = live.history.lines(live.moments, including: letters)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                ForEach(lines) { line in
                    row(line).padding(.horizontal, 20)
                }
            }
            .scrollTargetLayout()
            .padding(.vertical, 16)
        }
        .scrollDismissesKeyboard(.interactively)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(reading == .latest ? .bottom : .top, for: .sizeChanges)
        .scrollPosition($position)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentSize.height + geometry.contentInsets.bottom - geometry.visibleRect.maxY < 28
        } action: { _, atEnd in
            guard atEnd || position.isPositionedByUser || position.viewID(type: ThreadHistory.Line.ID.self) != nil else { return }
            if atEnd {
                reading = .latest
            } else if reading == .latest {
                reading = .earlier
            }
        }
        .onChange(of: live.moments.last) {
            if reading == .latest { position.scrollTo(edge: .bottom) } else { reading = .newActivity }
        }
        .onChange(of: lines.last?.id) {
            if reading == .latest { position.scrollTo(edge: .bottom) }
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
                                ReplyPhoto(id: id, task: task.id, list: list)
                            }
                        }
                    }
                    if declined, let id = line.message {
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
                    if line.phase == .local, let id = line.message {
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
        case .said(let seq, .agent, let text, _):
            ThreadMessage(
                author: task.role != nil ? task.title : task.agentName, text: text,
                question: state.question.flatMap { live.history.questions[$0.id] } == seq,
                latest: seq == live.moments.last?.id
            )
        case .run(_, let steps, let skipped):
            StepRun(steps: steps, skipped: skipped)
        case .asked(let seq, let wait, let tool, let summary, let allowed):
            PermissionCard(
                tool: tool, summary: summary, allowed: allowed, wait: live.digest.current.first { $0.id == wait && $0.opened == seq },
                task: task, list: list,
                waits: live.digest.current, review: review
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
