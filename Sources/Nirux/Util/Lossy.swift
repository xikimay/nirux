import Foundation

/// An element decoded if it can be, skipped if not.
struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }

    static func array<Key: CodingKey>(_ container: KeyedDecodingContainer<Key>, _ key: Key) -> [Value] {
        ((try? container.decodeIfPresent([Lossy<Value>].self, forKey: key)) ?? []).compactMap(\.value)
    }
}

/// An array saved whole, read back without the elements that can't be.
struct LossyArray<Element: Codable>: Codable {
    var elements: [Element]

    init(_ elements: [Element]) {
        self.elements = elements
    }

    init(from decoder: Decoder) throws {
        elements = ((try? [Lossy<Element>](from: decoder)) ?? []).compactMap(\.value)
    }

    func encode(to encoder: Encoder) throws {
        try elements.encode(to: encoder)
    }
}
