import XCTest

final class PhoneTranslationTests: XCTestCase {
    func testFrenchUsesTheSameValuesAsEnglish() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Apps/iOS/Nirux/fr.lproj/Localizable.strings")
        let french = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: String])
        XCTAssertFalse(french.isEmpty)
        for (english, translation) in french {
            XCTAssertEqual(try values(in: translation), try values(in: english), english)
        }
    }

    /// The type of each value by its position, which a translation can change.
    private func values(in text: String) throws -> [Int: String] {
        var values: [Int: String] = [:]
        for match in text.matches(of: try Regex(#"%(?:(\d+)\$)?(lld|@)"#, as: (Substring, Substring?, Substring).self)) {
            values[match.1.flatMap { Int($0) } ?? values.count + 1] = String(match.2)
        }
        return values
    }
}
