import Foundation

extension UnsafeRawBufferPointer {
    func containsBytes(_ marker: [UInt8]) -> Bool {
        marker.withUnsafeBytes(containsBytes(of:))
    }

    /// Check 32 possible starts together. Only blocks with a matching first,
    /// middle and last byte need a full comparison. Bound the overlap for long needles.
    private func containsBytes(of needle: UnsafeRawBufferPointer) -> Bool {
        typealias Block = SIMD32<UInt8>
        guard let base = baseAddress, count >= needle.count else { return false }
        var start = 0
        if (2...Block.scalarCount).contains(needle.count) {
            let middle = needle.count / 2
            let end = needle.count - 1
            let span = Block.scalarCount + end
            let first = Block(repeating: needle[0])
            let mid = Block(repeating: needle[middle])
            let last = Block(repeating: needle[end])
            while start + span <= count {
                let block = base + start
                let heads = block.loadUnaligned(as: Block.self) .== first
                let centers = block.loadUnaligned(fromByteOffset: middle, as: Block.self) .== mid
                let tails = block.loadUnaligned(fromByteOffset: end, as: Block.self) .== last
                if any(heads .& centers .& tails), memmem(block, span, needle.baseAddress, needle.count) != nil { return true }
                start += Block.scalarCount
            }
        }
        return memmem(base + start, count - start, needle.baseAddress, needle.count) != nil
    }
}
