import Foundation
@testable import NiruxCore
import Testing

struct ClaudeTranscriptTests {
    @Test func onlyTheFirstMessageContentCounts() {
        let cases: [(String, Bool)] = [
            (#"{"message":{"content":[{"type":"tool_use","input":{"content":"code"}}]}}"#, true),
            (#"{"id":1,"message" : {"role":"assistant", "content" : [ ]}}"#, true),
            (#"{"metadata":{"message":{"content":[]}},"message":{"content":"string"}}"#, false),
            (#"{"message":{"content":"string","content":[]}}"#, false),
            (#"{"message":{"content":"string"},"message":{"content":[]}}"#, false),
            (#"{"message":{"content":"[not an array]"}}"#, false),
            (#"{"message":{"content":"#, false),
            (#"{"message":{"cont\u0065nt":[]}}"#, false)
        ]
        for (line, expected) in cases {
            #expect(Data(line.utf8).withUnsafeBytes(ClaudeTranscript.hasContentArray) == expected)
        }
    }
}
