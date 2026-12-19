import NiruxCore
import SwiftUI

struct PermissionSheet: View {
    let request: TaskRequest
    let list: TaskList
    /// Opens the thread, unless the sheet covers it.
    var read: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var contentHeight: CGFloat = 360
    @State private var decisionsHeight: CGFloat = 0
    @State private var position = ScrollPosition(edge: .top)
    /// Why this sheet's answer didn't hold, kept once the wait has closed.
    @State private var refusal: String?

    var body: some View {
        VStack(spacing: 0) {
            let task = request.current(in: list)
            ScrollView {
                VStack {
                    if let task {
                        permission(in: task)
                    } else {
                        VStack(spacing: 16) {
                            Text("Session no longer available").font(.headline)
                            Button("Close") { dismiss() }.buttonStyle(.glassProminent)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.top, 32)
                .padding(.bottom, 8)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
            }
            .scrollPosition($position)
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicatorsFlash(onAppear: true)
            VStack {
                if let task {
                    decisions(in: task)
                        .padding(.horizontal, 24)
                        .padding(.top, 8)
                        .padding(.bottom, 24)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { decisionsHeight = $0 }
        }
        .presentationBackground { HomeBackground() }
        .presentationDetents([.height(contentHeight + decisionsHeight), .large])
        .presentationDragIndicator(.visible)
    }

    private func isPending(in task: NiruxCloud.TaskSummary) -> Bool {
        list.waits(task).contains(request.wait) && !list.isAnswered(request.wait, in: task)
    }

    private func permission(in task: NiruxCloud.TaskSummary) -> some View {
        let wait = request.wait
        let pending = isPending(in: task)
        let sending = list.isAnswering(wait, in: task)
        let unavailable = pending && task.requiresLeadAccess && list.destination(task.id) == nil ? ReplyAvailability.readOnly.notice : nil
        let notice = unavailable ?? refusal ?? list.refusal(wait, in: task)
        return VStack(alignment: .leading, spacing: 16) {
            if let (tool, summary) = request.permission {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Allow \(tool)?", systemImage: "hand.raised")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color(uiColor: Theme.Color.permission))
                    Text([task.space?.name, task.title, task.agentName].compactMap { $0 }.joined(separator: " / "))
                        .font(.subheadline)
                        .foregroundStyle(Color.primary.opacity(0.78))
                }
                Text(summary)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(.fill.quaternary, in: .rect(cornerRadius: 15))
            }
            if let read {
                Button(action: read) {
                    Label("Read thread", systemImage: "text.bubble").frame(minHeight: 44).contentShape(.rect)
                }
                .font(.subheadline.weight(.medium))
            }
            if wait.pushesOrMerges {
                Label("Push or merge. Confirm with Face ID, Touch ID or your passcode.", systemImage: "lock.shield")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(unavailable == nil ? .orange : .primary)
            }
            if sending { ProgressView("Sending answer…").frame(maxWidth: .infinity) }
        }
        .onChange(of: pending) {
            if !pending, !list.isAnswering(wait, in: task), refusal == nil { dismiss() }
        }
        // Why: at the largest text sizes, what follows the tap is below the fold.
        .onChange(of: sending) { if sending { position.scrollTo(edge: .bottom) } }
        .onChange(of: notice) { if notice != nil { position.scrollTo(edge: .bottom) } }
    }

    private func decisions(in task: NiruxCloud.TaskSummary) -> some View {
        VStack(spacing: 16) {
            ViewThatFits(in: .horizontal) {
                Halves { answers }
                VStack { answers }
            }
            .controlSize(.large)
            .disabled(!request.canDecide(in: list))
            Button(role: .cancel) { dismiss() } label: {
                Text(isPending(in: task) && !list.isAnswering(request.wait, in: task) ? "Leave pending" : "Close")
                    .frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
            }
        }
    }

    @ViewBuilder private var answers: some View {
        Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }
            .buttonStyle(.glass)
            .tint(.red)
        Button { decide(true) } label: {
            Label("Allow", systemImage: request.wait.pushesOrMerges ? "lock.shield" : "checkmark").frame(maxWidth: .infinity)
        }
        .buttonStyle(.glassProminent)
        .foregroundStyle(scheme == .dark ? Color.black : Color.white)
    }

    private func decide(_ allow: Bool) {
        request.decide(allow, in: list) { held in
            refusal = held ? nil : list.refusal(request.wait, in: request.task)
            if held { dismiss() }
        }
    }
}

/// Why: a stack's ideal width adds up uneven labels, so `ViewThatFits` would keep halves too narrow for the longer one.
private struct Halves: Layout {
    private let spacing: CGFloat = 12

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let half = proposal.width.map { ($0 - spacing) / 2 } ?? subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        let height = subviews.map { $0.sizeThatFits(.init(width: half, height: nil)).height }.max() ?? 0
        return CGSize(width: half * 2 + spacing, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let half = (bounds.width - spacing) / 2
        for (index, view) in subviews.enumerated() {
            view.place(at: CGPoint(x: bounds.minX + CGFloat(index) * (half + spacing), y: bounds.minY), proposal: .init(width: half, height: bounds.height))
        }
    }
}
