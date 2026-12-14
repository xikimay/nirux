import Foundation

extension UnsafeRawBufferPointer {
    /// Check 32 possible starts together. Only blocks with a matching first,
    /// middle and last byte need a full comparison. Bound the overlap for long needles.
    func containsBytes(_ marker: [UInt8]) -> Bool {
        typealias Block = SIMD32<UInt8>
        guard let base = baseAddress, count >= marker.count else { return false }
        return marker.withUnsafeBytes { (needle: UnsafeRawBufferPointer) -> Bool in
            var start = 0
            if (2...Block.scalarCount).contains(needle.count) {
                let span = Block.scalarCount - 1 + needle.count
                let middle = needle.count / 2
                let first = Block(repeating: needle[0])
                let mid = Block(repeating: needle[middle])
                let last = Block(repeating: needle[needle.count - 1])
                while start + span <= count {
                    let block = base + start
                    let heads = block.loadUnaligned(as: Block.self) .== first
                    let centers = (block + middle).loadUnaligned(as: Block.self) .== mid
                    let pairs = heads .& centers
                    let tails = (block + needle.count - 1).loadUnaligned(as: Block.self) .== last
                    let candidates = pairs .& tails
                    if any(candidates), memmem(block, span, needle.baseAddress, needle.count) != nil { return true }
                    start += Block.scalarCount
                }
            }
            return memmem(base + start, count - start, needle.baseAddress, needle.count) != nil
        }
    }
}
