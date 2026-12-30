import Foundation
import NiruxCore

extension TaskList {
    struct LeadVisit: Equatable, Sendable {
        let scope: NiruxCloud.LeadScope
        let id = UUID()
    }

    func fetchLeads() async throws -> [NiruxCloud.TaskSummary]? {
        guard let activation = notes.activation else { throw CancellationError() }
        let check: @Sendable () async throws -> Void = { [weak self] in
            guard await self?.notes.isActive(activation) == true else { throw CancellationError() }
        }
        let features = try await link.call(checking: check) { try await $0.capabilities() }
        serverVersion = features.version
        guard features.offersLeadConversations else { return nil }
        return try await link.call(checking: check) {
            try await $0.leads(includingAgy: features.offersLeadConversation(for: .agy))
        }
    }

    func readLeads() async throws -> [NiruxCloud.TaskSummary]? {
        do {
            return try await fetchLeads()
        } catch let failure as NiruxCloudClient.Failure where failure.saysThePhoneIsGone {
            throw failure
        } catch {
            return nil
        }
    }

    func leadBinding(for task: String) -> AgentBinding? {
        visits[task] == nil ? nil : binding(of: task)
    }

    func currentLead(_ row: NiruxCloud.TaskSummary) -> Bool {
        guard let visit = visits[row.id], digests[row.id] != nil else { return false }
        return NiruxCloud.LeadScope(row, device: link.phone.device) == visit.scope && notes.activation != nil
    }

    func canAnswer(_ row: NiruxCloud.TaskSummary, wait: NiruxCloud.Wait, command: NiruxCloud.Command) -> Bool {
        guard row.requiresLeadAccess || notes.value.leadScopes?[row.id] != nil else { return true }
        guard currentLead(row), !unread.contains(row.id),
              destination(row.id) != nil,
              digests[row.id]?.current.contains(wait) == true else { return false }
        switch (wait.ask, command) {
        case (.reply, .message(let text, wait.id?, let images)):
            return digests[row.id]?.question == wait && !NiruxCloud.DirectMessage.readsAsCommand(text)
                && (!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !images.isEmpty)
        case (.permission, .permission(wait.id, _)): return true
        default: return false
        }
    }

    func withJournal<Result: Sendable>(
        _ task: String, activation: UUID, visit: LeadVisit?,
        checking check: @escaping @MainActor @Sendable () -> Bool = { true },
        _ operation: @escaping @Sendable (NiruxCloudClient) async throws -> Result
    ) async throws -> Result {
        let validate: @Sendable () async throws -> Void = { [weak self] in
            try Task.checkCancellation()
            try await MainActor.run {
                guard let self, self.notes.isActive(activation), self.visits[task] == visit,
                      self.notes.value.leadScopes?[task] == visit?.scope, check() else { throw CancellationError() }
            }
        }
        do {
            return try await link.call(checking: validate) { client in
                let bound = visit.map { client.forLead($0.scope, checking: validate) } ?? client
                return try await operation(bound)
            }
        } catch let failure as NiruxCloudClient.Failure {
            if let visit, visits[task] == visit {
                switch failure {
                case .refused, .signInAsked, .answered(401, _), .answered(403, _), .answered(404, _): withdrawLead(task)
                case .answered(409, _): pauseLeadDelivery(task)
                default: break
                }
            }
            throw failure
        }
    }

    func readJournal(
        _ task: String, after: Int, activation: UUID, visit: LeadVisit?
    ) async throws -> [NiruxCloud.Entry] {
        do {
            let entries = try await withJournal(task, activation: activation, visit: visit) {
                try await $0.wholeJournal(task, after: after)
            }
            if let visit { try visit.scope.validate(entries, after: after) }
            return entries
        } catch {
            // An expired offer still permits journal reads.
            if let visit, visits[task] == visit, case NiruxCloudClient.Failure.answered(409, "conversation unavailable") = error {
                withdrawLead(task)
                notes.value.retireLeads([task])
            }
            throw error
        }
    }

    func readPhoto(_ id: UUID, in task: String, activation: UUID) async throws -> NiruxCloud.Picture {
        try await withJournal(task, activation: activation, visit: visits[task]) { try await $0.image(id, of: task) }
    }
}
