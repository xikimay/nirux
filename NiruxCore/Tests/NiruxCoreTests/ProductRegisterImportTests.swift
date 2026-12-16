import Foundation
import NiruxCore
import Testing

/// `product.json` as the build before the journals wrote it, with made-up tasks.
struct ProductRegisterImportTests {
    static let v1 = #"""
{"schemaVersion":1,"register":{"items":[{"prerequisites":[],"sessions":[{"title":"Pairing","id":"ios"},{"title":"Routing","id":"mac"}],"checks":[{"note":"Both arrived on A","criterion":"Two Macs answer\n\nOn a real iPhone","passed":false,"date":800000000.25},{"note":"A and B","criterion":"Two Macs answer\n\nOn a real iPhone","passed":true,"date":800000100.5}],"id":"00000000-0000-4000-8000-000000000001","needsCheck":false,"brief":{"title":"Pair several Macs","detail":"One iPhone, two Macs","criterion":"Two Macs answer\n\nOn a real iPhone","priority":"high","linearURL":"https:\/\/linear.app\/demo\/issue\/DEM-12\/pair"},"number":1},
{"prerequisites":[],"sessions":[],"checks":[{"note":"Signed in","criterion":"Signs in","passed":true,"date":800000200}],"id":"00000000-0000-4000-8000-000000000002","needsCheck":false,"delivery":{"date":800000300,"version":"1.0"},"brief":{"title":"Accounts","detail":"","criterion":"Signs in","priority":"normal","linearURL":""},"number":2},
{"prerequisites":["00000000-0000-4000-8000-000000000002","00000000-0000-4000-8000-000000000001"],"sessions":[],"checks":[],"id":"00000000-0000-4000-8000-000000000003","needsCheck":true,"brief":{"detail":"","criterion":"Replies","priority":"low","linearURL":"","title":"Reply from iPhone"},"number":3},
{"id":"00000000-0000-4000-8000-000000000004","brief":{"detail":"","criterion":"","priority":"normal","linearURL":"","title":"Only an idea"},"needsCheck":true,"sessions":[],"checks":[],"number":4,"prerequisites":[]},
{"id":"00000000-0000-4000-8000-000000000005","brief":{"detail":"","criterion":"New words","priority":"normal","linearURL":"","title":"Edited since"},"needsCheck":true,"sessions":[],"checks":[{"criterion":"Old words","note":"Seen","date":800000400,"passed":true}],"number":5,"prerequisites":[]},
{"id":"00000000-0000-4000-8000-000000000006","brief":{"detail":"","criterion":"Same words","priority":"normal","linearURL":"","title":"Asked again"},"needsCheck":true,"sessions":[{"id":"more","title":"More"}],"checks":[{"criterion":"Same words","note":"Seen","date":800000500,"passed":true}],"number":6,"prerequisites":[]},
{"id":"00000000-0000-4000-8000-000000000007","brief":{"detail":"","criterion":"Works","priority":"normal","linearURL":"","title":"Fails"},"needsCheck":false,"sessions":[],"checks":[{"criterion":"Works","note":"It doesn't","date":800000600,"passed":false}],"number":7,"prerequisites":[]}]}}
"""#

    private func withFile(_ body: (URL, ProductRegister.Store) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("product.json")
        try Data(Self.v1.utf8).write(to: url)
        try body(url, ProductRegister.Store(fileURL: url))
    }

    @Test func theOldRegisterReadsAsTheSameTasksAndReadingWritesNothing() throws {
        try withFile { url, store in
            let items = try store.load().items
            #expect(items.map(\.reference) == ["P-1", "P-2", "P-3", "P-4", "P-5", "P-6", "P-7"])
            #expect(items.map(\.stage) == [.proof, .delivered, .brief, .brief, .build, .build, .build])
            #expect(items.map { $0.check?.passed } == [true, true, nil, nil, nil, nil, false])
            let pair = items[0]
            #expect(pair.brief.criteria == ["Two Macs answer\n\nOn a real iPhone"], "one criterion, whatever its lines")
            #expect(pair.brief.priority == .high && pair.brief.linearKey == "DEM-12" && pair.brief.detail == "One iPhone, two Macs")
            #expect(pair.sessions.map(\.id) == ["ios", "mac"])
            #expect(pair.checks.map(\.seen.note) == ["Both arrived on A", "A and B"])
            #expect(pair.check?.date == Date(timeIntervalSinceReferenceDate: 800_000_100.5))
            #expect(items[1].delivery?.version == "1.0")
            #expect(items[2].prerequisites == [items[1].id, items[0].id])
            #expect(items[4].checks.map(\.criterion) == ["Old words"])
            #expect(pair.events.first?.when == nil, "schema 1 gave its creation no date")
            #expect(try store.load().items == items, "reading again tells the same journals")
            try store.update { try $0.record(.priority(to: .high), on: pair.id, at: Date()) }
            #expect(try Data(contentsOf: url) == Data(Self.v1.utf8))
            #expect(!FileManager.default.fileExists(atPath: store.backupURL.path))
        }
    }

    @Test func theFirstChangeKeepsTheOldBytesAndPuttingThemBackUndoesTheImport() throws {
        try withFile { url, store in
            let before = try store.load()
            let idea = before.items[3].id
            let after = try store.update { try $0.record(.priority(to: .high), on: idea, at: Date(timeIntervalSince1970: 100)) }
            #expect(try store.load() == after)
            #expect(after.items.filter { $0.id != idea } == before.items.filter { $0.id != idea })
            #expect(try Data(contentsOf: url) != Data(Self.v1.utf8))
            #expect(try Data(contentsOf: store.backupURL) == Data(Self.v1.utf8))

            try store.update { try $0.record(.priority(to: .low), on: idea, at: Date(timeIntervalSince1970: 101)) }
            #expect(try Data(contentsOf: store.backupURL) == Data(Self.v1.utf8), "only the import writes the copy")

            try Data(contentsOf: store.backupURL).write(to: url)
            #expect(try store.load() == before)
        }
    }

    @Test func anOldRegisterThatWouldReadDifferentlyIsLeftAlone() throws {
        let changes = [
            (#""needsCheck":false,"brief":{"title":"Pair"#, #""needsCheck":true,"brief":{"title":"Pair"#, true),
            (#""criterion":"Works","priority""#, #""criterion":"Works well","priority""#, false),
            (#""number":7"#, #""number":8"#, false),
            (#""linearURL":"","title":"Fails""#, #""linearURL":"https://linear.app/demo/issue/DEM-12","title":"Fails""#, false)
        ]
        for (old, new, reads) in changes {
            try withFile { url, store in
                let bytes = Data(Self.v1.replacingOccurrences(of: old, with: new).utf8)
                #expect(bytes != Data(Self.v1.utf8))
                try bytes.write(to: url)
                #expect(((try? store.load()) != nil) == reads, "\(new)")
                if !reads { #expect(throws: ProductRegister.Problem.self) { try store.update { try $0.add(.init(title: "B"), id: UUID(), at: Date()) } } }
                #expect(try Data(contentsOf: url) == bytes)
            }
        }
    }
}
