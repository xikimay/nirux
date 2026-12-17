import Foundation

extension ProductRegister {
    /// `product.json`. Schema 1 kept each task's state and is read as the journals that tell it (`V1`); the first
    /// change writes schema 2, which a build that reads 1 refuses, and keeps the old bytes in `product.v1.json`.
    /// Schema 3 added Linear. Schema 4 adds launches, reversible links and commit evidence.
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
        public var previousURL: URL { fileURL.deletingPathExtension().appendingPathExtension("before-tracking.json") }
        private let maxBytes: Int

        public init(fileURL: URL, maxBytes: Int = 16 << 20) {
            self.fileURL = fileURL
            self.maxBytes = maxBytes
        }

        public func load() throws -> ProductRegister { try read().register }

        private func read() throws -> (register: ProductRegister, previous: Data?, version: Int) {
            switch RegularFileRead.read(fileURL, maxBytes: maxBytes) {
            case .missing: return (ProductRegister(), nil, 0)
            case .data(let data):
                let decoder = JSONDecoder()
                switch (try? decoder.decode(Header.self, from: data))?.schemaVersion {
                case 1:
                    if let old = try? decoder.decode(V1.File.self, from: data).register, let register = old.journals, register.isValid {
                        return (register, data, 1)
                    }
                case 2, 3, 4:
                    if let file = try? decoder.decode(File.self, from: data), file.register.isValid {
                        return (file.register, data, file.schemaVersion)
                    }
                default: break
                }
                throw Problem("Nirux can’t read this version of the product register.")
            case .tooLarge, .notARegularFile, .unreadableBytes:
                throw Problem("The product register can’t be read safely. Check \(fileURL.path).")
            }
        }

        @discardableResult
        public func update(_ change: (inout ProductRegister) throws -> Void) throws -> ProductRegister {
            let (saved, previous, version) = try read()
            var register = saved
            try change(&register)
            guard register != saved else { return saved }
            let schema = register.schema
            let data = try JSONEncoder().encode(File(schemaVersion: schema, register: register))
            guard data.count <= maxBytes else { throw Problem("The product register is full.") }
            if let previous, version == 1 { try PrivateFileWrite.write(previous, to: backupURL) }
            if let previous, schema == 4, version < 4 { try PrivateFileWrite.write(previous, to: previousURL) }
            try PrivateFileWrite.write(data, to: fileURL)
            return register
        }
    }

    private var schema: Int {
        var version = 2
        for item in items {
            for event in item.events {
                switch event.change {
                case .suggested, .declined, .reserved, .requested, .associated, .revertedLinks, .headChanged, .revision, .nightly: return 4
                case .session where event.by != .user: return 4
                case .identified: version = 3
                default: break
                }
            }
        }
        return version
    }

    private var isValid: Bool {
        var requests = Set<String>()
        var launches = Set<String>()
        var workspaces = Set<String>()
        var ids = Set<UUID>()
        var issues = Set<String>()
        for (index, item) in items.enumerated() {
            if let key = item.requestKey, !requests.insert(key).inserted { return false }
            for launch in item.launches {
                guard launches.insert(launch.key).inserted, workspaces.insert(launch.workspace).inserted else { return false }
            }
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
