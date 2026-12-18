import NiruxCore
import SwiftUI

struct PermissionSheet: View {
    let request: TaskRequest
    let list: TaskList
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @State private var height: CGFloat = 360
    /// Why this sheet's answer didn't hold, kept once the wait has closed.
    @State private var refusal: String?

    var body: some View {
        ScrollView {
            content
                .padding(24)
                .padding(.top, 8)
                .frame(maxWidth: .infinity)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .presentationBackground { HomeBackground() }
        .presentationDetents([.height(height), .large])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder private var content: some View {
        if let task = request.current(in: list) {
            permission(in: task)
        } else {
            VStack(spacing: 16) {
                Text("Session no longer available").font(.headline)
                Button("Close") { dismiss() }.buttonStyle(.glassProminent)
            }
        }
    }

    private func permission(in task: NiruxCloud.TaskSummary) -> some View {
        let wait = request.wait
        let pending = list.waits(task).contains(wait) && !list.isAnswered(wait, in: task)
        let sending = list.isAnswering(wait, in: task)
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
            if wait.pushesOrMerges {
                Label("Push or merge. Confirm with Face ID, Touch ID or your passcode.", systemImage: "lock.shield")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }
            if pending, task.requiresLeadAccess, list.destination(task.id) == nil, let notice = ReplyAvailability.readOnly.notice {
                Text(notice).font(.footnote)
            } else if let refusal = refusal ?? list.refusal(wait, in: task) {
                Text(refusal).font(.footnote).foregroundStyle(.orange)
            }
            if sending { ProgressView("Sending answer…").frame(maxWidth: .infinity) }
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
                    .tint(.red)
                Button { decide(true) } label: {
                    Label("Allow", systemImage: wait.pushesOrMerges ? "lock.shield" : "checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .foregroundStyle(scheme == .dark ? Color.black : Color.white)
            }
            .controlSize(.large)
            .disabled(!request.canDecide(in: list))
            Button(role: .cancel) { dismiss() } label: {
                Text(pending && !sending ? "Leave pending" : "Close").frame(maxWidth: .infinity, minHeight: 44).contentShape(.rect)
            }
        }
        .onChange(of: pending) {
            if !pending, !list.isAnswering(wait, in: task), refusal == nil { dismiss() }
        }
    }

    private func decide(_ allow: Bool) {
        request.decide(allow, in: list) { held in
            refusal = held ? nil : list.refusal(request.wait, in: request.task)
            if held { dismiss() }
        }
    }
}
