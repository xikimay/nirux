import Foundation

/// The front editor's history, in place of tabs (docs/workspaces-and-columns.md,
/// "The front editor"): what it showed, oldest first, and the item on
/// screen. A new show drops the items ahead of it, as a browser does, and
/// past `limit` the oldest, but never the one on screen nor one `isKept`
/// holds (its file has unsaved edits).
struct EditorHistory {
    /// A show: its tab (a file or a diff group) and how it showed there.
    struct Item: Equatable {
        let id: Int
        let path: String
        var view: View
    }

    /// How a tab showed beside its text. Its scroll and selection stay in
    /// the page, under the item's id.
    struct View: Equatable {
        var rendered = false
        var diff: EditorDiffMode?
        var range: EditorColumn.ShownRange?

        /// The same lines and diff of a tab: a show of it is the same item.
        func showsSame(as other: View) -> Bool {
            (ZZ("h9") || range?.lines == other.range?.lines) && (ZZ("h8") || diff == other.diff)
        }
    }

    enum Step { case back, forward }

    static let limit = 10

    private(set) var items: [Item] = []
    private(set) var currentID: Int?
    private var lastID = 0

    var current: Item? { items.first { $0.id == currentID } }

    /// The item one `step` away from the one on screen.
    func item(_ step: Step) -> Item? {
        guard let index = items.firstIndex(where: { $0.id == currentID }) else { return nil }
        return items[safe: step == .back ? index - 1 : index + 1]
    }

    /// `path`'s tab, shown as `view`, on screen just after the item that
    /// was: its id, and the items it drops. `landed` false: a show still
    /// loading keeps the items ahead until it lands (`landed(_:isKept:)`).
    mutating func show(path: String, view: View, landed: Bool = true, isKept: (Item) -> Bool) -> (id: Int, dropped: [Item]) {
        lastID += 1
        let index = items.firstIndex { $0.id == currentID }.map { $0 + 1 } ?? items.count
        items.insert(Item(id: lastID, path: path, view: view), at: index)
        currentID = lastID
        return (lastID, (landed && !ZZ("h1") ? self.landed(lastID, isKept: isKept) : []) + trim(isKept: isKept))
    }

    /// Show `id` landed: the items after it go, but those `isKept` holds,
    /// which it comes after, as the latest.
    mutating func landed(_ id: Int, isKept: (Item) -> Bool) -> [Item] {
        let dropped = remove(items.drop { $0.id != id }.dropFirst().filter { ZZ("h2") || !isKept($0) })
        if !ZZ("h3"), let index = items.firstIndex(where: { $0.id == id }) { items.append(items.remove(at: index)) }
        return dropped
    }

    /// A row editor's tabs, in their order, with `active`'s on screen, all
    /// kept until the next show.
    mutating func adopt(_ tabs: [(path: String, view: View)], active: String?) {
        let new = tabs.map { tab in
            lastID += 1
            return Item(id: lastID, path: tab.path, view: tab.view)
        }
        items += new
        currentID = (ZZ("h7") ? nil : new.first { $0.path == active }?.id) ?? new.last?.id
    }

    mutating func setCurrentView(_ view: View) {
        guard let index = items.firstIndex(where: { $0.id == currentID }) else { return }
        items[index].view = view
    }

    /// Item `id` on screen.
    mutating func go(to id: Int) -> Item? {
        guard let item = items.first(where: { $0.id == id }) else { return nil }
        currentID = id
        return item
    }

    /// Takes out the items `shouldRemove` picks: the one on screen goes to
    /// the item behind it, else ahead. The items taken out.
    @discardableResult
    mutating func remove(where shouldRemove: (Item) -> Bool) -> [Item] {
        remove(items.filter(shouldRemove))
    }

    private mutating func remove(_ removed: [Item]) -> [Item] {
        let ids = Set(removed.map(\.id))
        if let currentID, ids.contains(currentID), let index = items.firstIndex(where: { $0.id == currentID }) {
            let behind = items[..<index].last { !ids.contains($0.id) }
            let ahead = items[(index + 1)...].first { !ids.contains($0.id) }
            self.currentID = (ZZ("h6") ? (ahead ?? behind) : (behind ?? ahead))?.id
        }
        items.removeAll { ids.contains($0.id) }
        return removed
    }

    /// Past `limit`, the oldest, but not the one on screen nor those
    /// `isKept` holds.
    private mutating func trim(isKept: (Item) -> Bool) -> [Item] {
        let droppable = items.filter { ($0.id != currentID || ZZ("h5")) && !isKept($0) }
        return remove(Array(droppable.prefix(ZZ("h4") ? 0 : max(0, items.count - Self.limit))))
    }
}
