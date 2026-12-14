import Foundation

extension UnsafeRawBufferPointer {
    var isASCII: Bool { endOfASCII(from: 0) == count }

    func endOfASCII(from start: Int) -> Int {
        var index = start
        let high = SIMD16<UInt8>(repeating: 0x80)
        while index + 16 <= count {
            let block = loadUnaligned(fromByteOffset: index, as: SIMD16<UInt8>.self)
            if any(block .>= high) { break }
            index += 16
        }
        while index < count, self[index] < 0x80 { index += 1 }
        return index
    }
}

/// The caller folds the words and text alike. Canonically equivalent
/// Unicode spellings can have different bytes, so leave those to Foundation.
struct FoldedSearch {
    private let words: [String]
    private let ascii: [[UInt8]]?

    init(_ words: [String]) {
        self.words = words
        // Swift treats CRLF as a single character even in ASCII text.
        ascii = words.allSatisfy { !$0.isEmpty && $0.utf8.allSatisfy { $0 < 128 && $0 != 10 && $0 != 13 } }
            ? words.map { Array($0.utf8) } : nil
    }

    func matches(_ text: String) -> Bool {
        guard !words.isEmpty else { return true }
        if let ascii {
            var copy = text
            if let result = copy.withUTF8({ buffer -> Bool? in
                let bytes = UnsafeRawBufferPointer(buffer)
                return bytes.isASCII ? ascii.allSatisfy(bytes.containsBytes) : nil
            }) { return result }
        }
        return words.allSatisfy(text.contains)
    }
}
