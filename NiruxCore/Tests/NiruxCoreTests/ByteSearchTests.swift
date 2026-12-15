import Foundation
import Testing
@testable import NiruxCore

struct ByteSearchTests {
    @Test func byteSearchMatchesMemmemForSlicesAndMarkersAcrossBlocks() {
        for size in [0, 1, 2, 3, 7, 20, 31, 32, 33, 80] {
            let marker = (0..<size).map { UInt8($0 + 1) }
            for offset in 0...65 {
                var line = [UInt8](repeating: 0, count: offset) + marker
                check(line, marker)
                line += [UInt8](repeating: 0, count: 64)
                check(line, marker)
                line[offset + size / 3] = 0
                check(line, marker)
            }
        }
    }

    private func check(_ line: [UInt8], _ marker: [UInt8]) {
        let slice = Data([255] + line + [255]).dropFirst().dropLast()
        let needle = Data(marker)
        let expected = slice.withUnsafeBytes { bytes in
            needle.withUnsafeBytes { memmem(bytes.baseAddress, bytes.count, $0.baseAddress, $0.count) != nil }
        }
        #expect(slice.contains(needle) == expected)
        #expect(slice.withUnsafeBytes { $0.containsBytes(marker) } == expected)
        let vector = slice.withUnsafeBytes { bytes in needle.withUnsafeBytes(bytes.vectorContainsBytes) }
        #expect(vector == expected)
    }
}
