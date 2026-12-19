import NiruxCore
import SwiftUI

enum ThreadReading { case latest, earlier, newActivity }

@MainActor @Observable
final class ThreadNavigation {
    var position: ScrollPosition
    var reading: ThreadReading
    var searching = false
    var focusComposer = false
    var citedPassage: String?
    var fits = false
    private(set) var target: ThreadPassage.ID?
    private var offset: CGFloat = 0

    init(restoring: Bool = false) {
        position = ScrollPosition(edge: restoring ? .top : .bottom)
        reading = restoring ? .earlier : .latest
    }

    func restore(_ mark: ThreadMark, through sequence: Int) {
        go(to: .init(line: mark.line, block: nil))
        offset = mark.offset
        reading = sequence > mark.through ? .newActivity : .earlier
    }

    func go(to sequence: Int) {
        go(to: .init(line: .journal(sequence), block: nil))
    }

    func go(to passage: ThreadPassage.ID) {
        target = passage
        offset = 0
        if reading == .latest { reading = .earlier }
        position.scrollTo(id: passage.line, anchor: .top)
    }

    func bottom() {
        target = nil
        reading = .latest
        position.scrollTo(edge: .bottom)
    }

    func movedByHand() {
        target = nil
    }

    // The lazy stack first locates the message, then its measured content locates the passage.
    func locate(_ passage: ThreadPassage.ID, at y: CGFloat, showsEnd: Bool) {
        guard target == passage else { return }
        if showsEnd { return bottom() }
        target = nil
        if passage.block != nil || offset != 0 {
            position.scrollTo(y: max(0, y + offset))
        }
    }
}

struct ThreadSearch: View {
    let lines: [ThreadHistory.Line]
    let author: String
    let select: (ThreadPassage.ID) -> Void
    @State private var query = ""
    @State private var matches: [ThreadPassage] = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(matches) { match in
                Button {
                    select(match.id)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(match.mine ? String(localized: "You") : author).font(.subheadline.bold())
                        Text(match.excerpt).foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
                }
            }
            .overlay {
                if matches.isEmpty, !query.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .navigationTitle("Find in thread")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search messages")
        .task(id: query) {
            let hits = await ThreadPassage.find(query, in: lines)
            if !Task.isCancelled { matches = hits }
        }
    }
}

struct ThreadLocator: View {
    let navigation: ThreadNavigation
    let passage: ThreadPassage.ID
    var last = false

    private struct Placement: Equatable {
        let y: CGFloat
        let showsEnd: Bool
    }

    var body: some View {
        Color.clear
            .onGeometryChange(for: Placement.self) { proxy in
                let frame = proxy.frame(in: .named("Transcript"))
                return Placement(y: frame.minY, showsEnd: last && frame.height <= (proxy.bounds(of: .scrollView)?.height ?? 0))
            } action: {
                navigation.locate(passage, at: $0.y, showsEnd: $0.showsEnd)
            }
    }
}

struct ThreadActions: View {
    let navigation: ThreadNavigation
    let latestReply: Int?

    var body: some View {
        Button("Find in thread", systemImage: "magnifyingglass") { navigation.searching = true }
        if let latestReply {
            Button("Latest reply", systemImage: "text.bubble") { navigation.go(to: latestReply) }
        }
        Button("Go to bottom", systemImage: "arrow.down.to.line") { navigation.bottom() }
    }
}
