import AppKit

// MARK: - The product tasks' tools (ProductTools)

extension NiruxShellView {
    func leadProductTool(_ tool: String, _ arguments: [String: Any], in space: WorkspaceProfile, answer: @escaping LeadAnswer) {
        Self.answering(answer) {
            switch tool {
            case ProductTools.readProduct: try productStore(ofSpace: space.id).load().read(arguments)
            case ProductTools.proposeProduct: try writeProduct(inSpace: space.id) { try $0.propose(arguments, id: UUID(), at: Date()) }
            default: try writeProduct(inSpace: space.id) { try $0.note(arguments, at: Date()) }
            }
        }
    }

    /// Its own space's product task first; a task moved since still works for the one it left.
    func taskProductNote(_ arguments: [String: Any], from caller: WorkspaceState, answer: @escaping LeadAnswer) {
        Self.answering(answer) {
            let spaces = [caller.profileID] + profiles.map(\.id).filter { $0 != caller.profileID }
            let spaceID = spaces.first { (try? productStore(ofSpace: $0).load())?.tasks(ofSession: caller.id).isEmpty == false }
            return try writeProduct(inSpace: spaceID ?? caller.profileID) { try $0.learn(arguments, session: caller.id, at: Date()) }
        }
    }

    /// Product shows the change at once, the selection where it was.
    private func writeProduct(inSpace spaceID: String, _ change: (inout ProductRegister) throws -> String) throws -> String {
        var text = ""
        let saved = try productStore(ofSpace: spaceID).update { text = try change(&$0) }
        if let productRegister, productRegister.space.id == spaceID {
            productRegister.accept(saved)
            productRegister.rebuild(reveal: false)
        }
        return text
    }

    private func productStore(ofSpace spaceID: String) throws -> ProductRegister.Store {
        guard let store = ProductRegister.Store(spaceID: spaceID) else { throw ProductRegister.Problem("Can't read Product in this space.") }
        return store
    }

    private static func answering(_ answer: LeadAnswer, _ text: () throws -> String) {
        do { answer(try text(), false) } catch { answer(String(describing: error), true) }
    }
}
