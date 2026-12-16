import Foundation

extension ProductRegister {
    /// `product.json`. Schema 1 kept each task's state and is read as the journals that tell it (`V1`); the first
    /// change writes schema 2, which a build that reads 1 refuses, and keeps the old bytes in `product.v1.json`.
    /// Schema 3 is 2 with Linear issues read in it.
    public struct Store: Sendable {
        private struct File: Codable {
            let schemaVersion: Int
            let register: ProductRegister
        }

        private struct Header: Decodable {
            let schemaVersion: Int
        }

        public let fileURL: URL
        public var backupURL: URL { fileURL.deletingPathExtension().appendingPathExtension("v1.json") }
        private let maxBytes: Int

        public init(fileURL: URL, maxBytes: Int = 16 << 20) {
            self.fileURL = fileURL
            self.maxBytes = maxBytes
        }

        public func load() throws -> ProductRegister { try read().register }

        private func read() throws -> (register: ProductRegister, v1: Data?) {
            switch RegularFileRead.read(fileURL, maxBytes: maxBytes) {
            case .missing: return (ProductRegister(), nil)
            case .data(let data):
                let decoder = JSONDecoder()
                switch (try? decoder.decode(Header.self, from: data))?.schemaVersion {
                case 1:
                    if let old = try? decoder.decode(V1.File.self, from: data).register, let register = old.journals, register.isValid {
                        return (register, data)
                    }
                case 2, 3:
                    if let register = try? decoder.decode(File.self, from: data).register, register.isValid { return (register, nil) }
                default: break
                }
                throw Problem("Nirux can’t read this version of the product register.")
            case .tooLarge, .notARegularFile, .unreadableBytes:
                throw Problem("The product register can’t be read safely. Check \(fileURL.path).")
            }
        }

        @discardableResult
        public func update(_ change: (inout ProductRegister) throws -> Void) throws -> ProductRegister {
            let (saved, v1) = try read()
            var register = saved
            try change(&register)
            guard register != saved else { return saved }
            let data = try JSONEncoder().encode(File(schemaVersion: register.items.contains { $0.course != $0.events } ? 3 : 2, register: register))
            guard data.count <= maxBytes else { throw Problem("The product register is full.") }
            if let v1 { try PrivateFileWrite.write(v1, to: backupURL) }
            try PrivateFileWrite.write(data, to: fileURL)
            return register
        }
    }

    private var isValid: Bool {
        var ids = Set<UUID>()
        var issues = Set<String>()
        for (index, item) in items.enumerated() {
            guard item.number == index + 1, ids.insert(item.id).inserted, !item.brief.title.isEmpty,
                  Set(item.brief.criteria.map(\.text)).count == item.brief.criteria.count else { return false }
            if !item.brief.linearURL.isEmpty {
                guard let key = item.brief.linearKey, issues.insert(key).inserted else { return false }
            }
        }
        return items.allSatisfy { item in
            item.prerequisites.allSatisfy { ids.contains($0) && $0 != item.id }
        }
    }
}
