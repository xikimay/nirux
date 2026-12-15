import Foundation

public enum ClaudeTranscript {
    /// Stop at the first message.content, before reading any tool input.
    /// If the prefix isn't understood, leave the line to JSONSerialization.
    public static func hasContentArray(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return false }
        var scanner = UTF8JSONScanner(base: base.assumingMemoryBound(to: UInt8.self), count: bytes.count)
        var isArray = false
        _ = scanner.scanObject { key, value in
            guard key.equals("message") else { return value.skipValue() }
            _ = value.scanObject { field, content in
                guard field.equals("content") else { return content.skipValue() }
                content.skipWhitespace()
                isArray = content.peek == 0x5B
                return false
            }
            return false
        }
        return isArray
    }
}
