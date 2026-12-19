import Foundation
import NiruxCore
import Testing

struct PathAndCollectionTests {
    @Test func abbreviatedPathsKeepShortPathsAndTheRequestedSuffix() {
        #expect("/usr/bin".abbreviatedPath() == "/usr/bin")
        #expect("/a/b/c".abbreviatedPath(maxComponents: 3) == "/a/b/c")
        #expect("/a/b/c/d/e".abbreviatedPath(maxComponents: 3) == "/.../c/d/e")
        #expect("/a/b/c/d/e".abbreviatedPath(maxComponents: 2) == "/.../d/e")
        #expect("/".abbreviatedPath() == "/")
    }

    @Test func homePathsKeepTheirTildeWhenShortened() {
        let home = NSHomeDirectory()
        #expect("\(home)/docs".abbreviatedPath() == "~/docs")
        #expect("\(home)/a/b/c/d/e".abbreviatedPath(maxComponents: 3) == "~/.../c/d/e")
        #expect("\(home)2".abbreviatedPath(maxComponents: .max) == "\(home)2")
    }

    @Test(arguments: ["/Users/me", "/Users/me/"])
    func onlyTheHomeFolderAndWhatIsInItTakeATilde(home: String) {
        #expect("/Users/me".tildePath(home: home) == "~")
        #expect("/Users/me/docs".tildePath(home: home) == "~/docs")
        #expect("/Users/me2".tildePath(home: home) == "/Users/me2")
        #expect("/Users/me2/docs".tildePath(home: home) == "/Users/me2/docs")
        #expect("/opt".tildePath(home: home) == "/opt")
    }

    @Test func aPathIsInsideItsFolderByWholeComponents() {
        #expect("/Users/me".isInside("/Users/me"))
        #expect("/Users/me/code".isInside("/Users/me"))
        #expect("/Users/me/code".isInside("/Users/me/"))
        #expect("/Users".isInside("/"))
        #expect(!"/Users/me2".isInside("/Users/me"))
        #expect(!"/Users".isInside("/Users/me"))
    }

    private static let words = [
        "", "'", "it's 'here'", "two words", "line\nbreak", "-rf", "$HOME `id` \\ \"quoted\"", "ends with \\", "\\'; b '", "\\\\'",
        // A quote that isn't a `Character` of its own.
        "a'\u{301} b", "a'\u{300} b", "a'\u{20DD} b", "a'\u{FE0F} b", "a'\u{200D} b", "a'\u{200C} b", "\u{D4E}' b", "\\\u{301}'"
    ]

    @Test(arguments: words)
    func aQuotedWordReachesTheShellAsItIs(word: String) throws {
        let shell = Process()
        let output = Pipe()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "printf '%s|' " + word.shellQuoted]
        shell.standardOutput = output
        try shell.run()
        #expect(output.fileHandleForReading.readDataToEndOfFile() == Data((word + "|").utf8))
    }

    @Test(arguments: words)
    func aQuotedWordIsOneWordByFishsRules(word: String) {
        #expect(fishWord(word.shellQuoted).map { Array($0.utf8) } == Array(word.utf8))
    }

    /// The word fish's manual (Quotes, Escaping Characters) reads in
    /// `text`: between single quotes only `\'` and `\\` are escapes,
    /// outside a `\` takes the punctuation after it as it is. Nil when a
    /// quote stays open, or something outside the quotes isn't escaped.
    private func fishWord(_ text: String) -> String? {
        var word = String.UnicodeScalarView()
        var rest = Substring(text).unicodeScalars
        var isQuoted = false
        while let scalar = rest.popFirst() {
            switch scalar {
            case "'": isQuoted.toggle()
            case "\\" where rest.first == "'" || rest.first == "\\": word.append(rest.removeFirst())
            case _ where isQuoted: word.append(scalar)
            default: return nil
            }
        }
        return isQuoted ? nil : String(word)
    }

    @Test func safeSubscriptRequiresAnExistingIndex() {
        let values = [10, 20, 30]
        #expect(values[safe: 0] == 10)
        #expect(values[safe: 2] == 30)
        #expect(values[safe: 3] == nil)
        #expect(values[safe: -1] == nil)
        let empty: [Int] = []
        #expect(empty[safe: 0] == nil)
    }
}
