import Foundation
import NiruxCore
import Testing

struct NiruxCommandTests {
    /// A home with the command installed and a stand-in `open` that writes
    /// the URL it was given.
    struct Sandbox {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("nirux-command-\(UUID().uuidString)")
        var home: String { root.appendingPathComponent("home").path }
        var opened: URL { root.appendingPathComponent("opened") }

        init() throws {
            let bin = root.appendingPathComponent("bin")
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let open = bin.appendingPathComponent("open")
            try Data("#!/bin/sh\nprintf '%s' \"$1\" > \"$OPENED\"\n".utf8).write(to: open)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: open.path)
            try NiruxCommand.install(home: home, files: FileManager.default)
        }

        /// Runs `nirux` with `arguments` from `folder`; its exit status and the
        /// URL `open` got, if it ran.
        func run(
            _ arguments: [String], from folder: URL, launchID: String? = nil, spaceID: String? = nil
        ) throws -> (status: Int32, url: URLComponents?) {
            try? FileManager.default.removeItem(at: opened)
            let process = Process()
            process.executableURL = NiruxCommand.file(home: home)
            process.arguments = arguments
            process.currentDirectoryURL = folder
            var environment = [
                "PATH": root.appendingPathComponent("bin").path + ":/usr/bin:/bin", "OPENED": opened.path,
                // A cd through CDPATH prints the folder it found.
                "CDPATH": root.path
            ]
            environment["NIRUX_LAUNCH_ID"] = launchID
            environment["NIRUX_PROFILE_ID"] = spaceID
            process.environment = environment
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            let url = (try? String(contentsOf: opened, encoding: .utf8)).flatMap(URLComponents.init(string:))
            return (process.terminationStatus, url)
        }
    }

    static func realPath(_ url: URL) -> String {
        guard let resolved = realpath(url.path, nil) else { return url.path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    @Test func opensTheFolderThroughItsLink() throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let folder = sandbox.root.appendingPathComponent("a b&c#d%e?f+g é")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        for arguments in [[], ["."], [folder.path]] {
            let (status, url) = try sandbox.run(arguments, from: folder)
            #expect(status == 0)
            #expect(url?.scheme == "nirux")
            #expect(url?.host == "new-workspace")
            #expect(url?.queryItems == [URLQueryItem(name: "cwd", value: Self.realPath(folder))], "\(arguments)")
        }
        let newline = sandbox.root.appendingPathComponent("line\n")
        try FileManager.default.createDirectory(at: newline, withIntermediateDirectories: true)
        #expect(try sandbox.run([newline.path], from: sandbox.root).url?.queryItems == [
            URLQueryItem(name: "cwd", value: Self.realPath(newline))
        ])

        let (_, url) = try sandbox.run(["home"], from: sandbox.root, launchID: "0a1b", spaceID: "space-1")
        #expect(url?.queryItems == [
            URLQueryItem(name: "cwd", value: Self.realPath(sandbox.root.appendingPathComponent("home"))),
            URLQueryItem(name: "launch", value: "0a1b"),
            URLQueryItem(name: "profile", value: "space-1")
        ])
    }

    @Test func opensNothingWithoutAFolder() throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        #expect(try sandbox.run(["missing"], from: sandbox.root) == (1, nil))
        #expect(try sandbox.run(["home", "home"], from: sandbox.root) == (64, nil))
    }

    @Test func installsOverItsOwnCopyOnly() throws {
        let sandbox = try Sandbox()
        defer { try? FileManager.default.removeItem(at: sandbox.root) }
        let file = NiruxCommand.file(home: sandbox.home)
        #expect(FileManager.default.isExecutableFile(atPath: file.path))
        try Data("#!/bin/sh\n# Nirux's command, older\n".utf8).write(to: file)
        try NiruxCommand.install(home: sandbox.home, files: FileManager.default)
        #expect(try String(contentsOf: file, encoding: .utf8) == NiruxCommand.script)

        let other = Data("#!/bin/sh\necho other\n".utf8)
        try other.write(to: file)
        #expect(throws: NiruxCommand.Taken.self) { try NiruxCommand.install(home: sandbox.home, files: FileManager.default) }
        #expect(try Data(contentsOf: file) == other)

        try FileManager.default.removeItem(at: file)
        let ours = sandbox.root.appendingPathComponent("elsewhere")
        try Data(NiruxCommand.script.utf8).write(to: ours)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: ours)
        #expect(throws: NiruxCommand.Taken.self, "a link isn't the script's own file") {
            try NiruxCommand.install(home: sandbox.home, files: FileManager.default)
        }
    }
}
