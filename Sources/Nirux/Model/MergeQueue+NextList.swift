extension MergeQueue {
    /// The pull requests the next Start proposes, in order, and whose they
    /// are: a Lead queues its own again, never the user's.
    struct NextList: Equatable {
        enum Author: String, Codable, Sendable {
            case user, lead
            /// A task, for its own pull request (`TaskAsk`).
            case task
        }

        private(set) var numbers: [Int] = []
        /// Those the Lead or a task put there, until the user changes the list.
        private var leads: Set<Int> = []
        /// In an order someone gave: additions go at the end, not by number.
        private var isReordered = false

        /// Whether a Lead may queue others in its place: none of it is the user's.
        var isLeads: Bool { leads.isSuperset(of: numbers) }

        /// A whole list, in this order.
        mutating func set(_ list: [Int], by author: Author) {
            switch author {
            case .user: confirmByUser(list)
            case .lead, .task: leads = Set(list)
            }
            numbers = list
            leads.formIntersection(list)
            isReordered = list != list.sorted()
        }

        mutating func add(_ number: Int, by author: Author) {
            numbers.append(number)
            if !isReordered { numbers.sort() }
            switch author {
            case .user: claimForUser()
            case .lead, .task: leads.insert(number)
            }
        }

        /// `confirmed` for a running train, after the rest. What the Lead
        /// confirms of the user's stays theirs.
        mutating func append(_ confirmed: [Int], by author: Author) {
            switch author {
            case .user: confirmByUser(confirmed)
            case .lead, .task: leads.formUnion(Set(confirmed).subtracting(numbers))
            }
            numbers = numbers.filter { !confirmed.contains($0) } + confirmed
        }

        /// An emptied list starts over by number.
        mutating func remove(where shouldRemove: (Int) -> Bool) {
            numbers.removeAll(where: shouldRemove)
            leads.formIntersection(numbers)
            if numbers.isEmpty { isReordered = false }
        }

        mutating func claimForUser() { leads = [] }

        /// Confirmed in the order it had, the list stays whose it was: only Nirux leaves some out of a sheet.
        private mutating func confirmByUser(_ confirmed: [Int]) {
            if numbers.filter(confirmed.contains) != confirmed { claimForUser() }
        }
    }
}

// MARK: - Across a relaunch

extension MergeQueue.NextList {
    /// What a saved queue didn't merge, in its order, but what the user took back: the user's, but for what it says is the Lead's.
    init(leftBy saved: MergeQueue.SavedQueue) {
        numbers = saved.entries.filter { $0.step != .done && !$0.isTakenBack }.map(\.number)
        leads = saved.leftStrayTrain ? [] : Set(saved.leads ?? []).intersection(numbers)
        isReordered = numbers != numbers.sorted()
    }

    /// What a saved queue says is the Lead's: the whole list, or nothing of it.
    var savedLeads: [Int]? { isLeads && !numbers.isEmpty ? numbers : nil }
}
