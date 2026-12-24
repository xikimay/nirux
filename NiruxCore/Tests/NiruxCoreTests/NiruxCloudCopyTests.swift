import Foundation
@testable import NiruxCore
import Testing

struct NiruxCloudCopyTests {
    @Test func aCopyGoesAsTheServerReadsIt() throws {
        let session = NiruxCloud.SessionCopy.Conversation(
            id: "3f9d", transcript: .init(from: 4, gzip: Data("zip".utf8)), memory: ["MEMORY.md": "- one"]
        )
        func json(_ code: NiruxCloud.SessionCopy.Code) throws -> NSDictionary? {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(NiruxCloud.SessionCopy(after: 2, through: 31, session: session, code: code)))
                as? NSDictionary
        }
        let conversation: NSDictionary = [
            "id": "3f9d", "transcript": ["from": 4, "gzip": "emlw"] as NSDictionary, "memory": ["MEMORY.md": "- one"] as NSDictionary
        ]
        #expect(try json(.repository(
            url: "https://github.com/acme/web.git", base: "b", branch: "fix/csv", head: "h", tree: "t", pack: Data("pack".utf8)
        )) == [
            "after": 2, "through": 31, "session": conversation,
            "code": [
                "kind": "repository", "url": "https://github.com/acme/web.git", "base": "b", "branch": "fix/csv", "head": "h", "tree": "t",
                "pack": "cGFjaw=="
            ] as NSDictionary
        ])
        #expect(try json(.folder(archive: Data("tar".utf8)))?["code"] as? NSDictionary == ["kind": "folder", "archive": "dGFy"])
    }
}
