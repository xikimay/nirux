import NiruxCore
import SwiftUI

struct PermissionSheet: View {
    let request: TaskRequest
    let list: TaskList
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var height: CGFloat = 320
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
        .presentationDetents([.height(height)])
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
        return VStack(alignment: .leading, spacing: 16) {
            if case .permission(let tool, let summary) = wait.ask {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Allow \(tool)?").font(.title3.weight(.semibold))
                    Text(task.title).font(.subheadline).foregroundStyle(.secondary)
                }
                Text(summary)
                    .font(.callout.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.fill.quaternary, in: .rect(cornerRadius: 12))
            }
            if wait.pushesOrMerges {
                Label("Push or merge. Confirm with Face ID, Touch ID or your passcode.", systemImage: "lock.shield")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if pending, task.requiresLeadAccess, list.destination(task.id) == nil, let notice = ReplyAvailability.readOnly.notice {
                Text(notice).font(.footnote)
            } else if let refusal = refusal ?? list.refusal(wait, in: task) {
                Text(refusal).font(.footnote).foregroundStyle(.orange)
            }
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                Button(role: .destructive) { decide(false) } label: { Text("Deny").frame(maxWidth: .infinity) }
                    .buttonStyle(.glass)
                Button { decide(true) } label: {
                    Label("Allow", systemImage: wait.pushesOrMerges ? "lock.shield" : "checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
            }
            .controlSize(.large)
            .disabled(!request.canDecide(in: list))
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
