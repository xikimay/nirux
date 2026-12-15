import Foundation

extension ProductRegister {
    public struct Store: Sendable {
        private struct File: Codable {
            let schemaVersion: Int
            let register: ProductRegister
        }

        public let fileURL: URL
        private let maxBytes: Int

        public init(fileURL: URL, maxBytes: Int = 4 << 20) {
            self.fileURL = fileURL
            self.maxBytes = maxBytes
        }

        public func load() throws -> ProductRegister {
            switch RegularFileRead.read(fileURL, maxBytes: maxBytes) {
            case .missing: return ProductRegister()
            case .data(let data):
                guard let file = try? JSONDecoder().decode(File.self, from: data), file.schemaVersion == 1,
                      file.register.isValid else { throw Problem("Nirux can’t read this version of the product register.") }
                return file.register
            case .tooLarge, .notARegularFile, .unreadableBytes:
                throw Problem("The product register can’t be read safely. Check \(fileURL.path).")
            }
        }

        @discardableResult
        public func update(_ change: (inout ProductRegister) throws -> Void) throws -> ProductRegister {
            let saved = try load()
            var register = saved
            try change(&register)
            guard register != saved else { return saved }
            let data = try JSONEncoder().encode(File(schemaVersion: 1, register: register))
            guard data.count <= maxBytes else { throw Problem("The product register is full.") }
            try PrivateFileWrite.write(data, to: fileURL)
            return register
        }
    }

    private var isValid: Bool {
        var ids = Set<UUID>()
        var issues = Set<String>()
        for (index, item) in items.enumerated() {
            guard item.number == index + 1, ids.insert(item.id).inserted,
                  !item.brief.title.isEmpty, Set(item.sessions.map(\.id)).count == item.sessions.count else { return false }
            if !item.brief.linearURL.isEmpty {
                guard let key = item.brief.linearKey, issues.insert(key).inserted else { return false }
            }
            if !item.needsCheck {
                guard let check = item.check, !check.criterion.isEmpty, check.criterion == item.brief.criterion,
                      !check.note.isEmpty else { return false }
            }
            if item.delivery != nil, item.check?.passed != true { return false }
        }
        return items.allSatisfy { item in
            item.prerequisites.allSatisfy { ids.contains($0) && $0 != item.id }
        }
    }
}
