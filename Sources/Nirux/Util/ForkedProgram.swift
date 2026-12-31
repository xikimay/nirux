import Darwin
import Darwin.crt_externs

/// A program a forked child becomes, with all the memory that takes allocated
/// before the fork. In the child only the forking thread is left: a lock of the
/// allocator or of the Swift runtime that another one held stays locked, and
/// making so much as an array there can trap or wait forever.
struct ForkedProgram {
    private let path: UnsafeMutablePointer<CChar>
    private let folder: UnsafeMutablePointer<CChar>
    private let arguments: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>
    private let environment: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>

    /// Its environment is Nirux's but for `variables`; nil takes one out.
    init(path: String, arguments: [String], changing variables: [String: String?], in folder: String) {
        self.path = strdup(path)
        self.folder = strdup(folder)
        self.arguments = Self.list(arguments.map { strdup($0) })
        environment = Self.list(Self.inherited(except: variables) + variables.compactMap { name, value in
            value.map { strdup("\(name)=\($0)") }
        })
    }

    func free() {
        for list in [arguments, environment] {
            var next = list
            while let string = next.pointee {
                Darwin.free(string)
                next += 1
            }
            list.deallocate()
        }
        Darwin.free(path)
        Darwin.free(folder)
    }

    /// In the child: C calls that are safe after a fork, and nothing that allocates.
    func run() -> Never {
        // A new terminal inherits both Nirux's signal dispositions and the forking thread's mask.
        signal(SIGINT, SIG_DFL)
        signal(SIGQUIT, SIG_DFL)
        signal(SIGTSTP, SIG_DFL)
        signal(SIGTTIN, SIG_DFL)
        signal(SIGTTOU, SIG_DFL)
        signal(SIGCHLD, SIG_DFL)
        signal(SIGPIPE, SIG_DFL)
        var mask = sigset_t()
        sigemptyset(&mask)
        sigprocmask(SIG_SETMASK, &mask, nil)
        chdir(folder)
        execve(path, arguments, environment)
        _exit(1)
    }

    /// Copied as bytes: a value need not be UTF-8.
    private static func inherited(except variables: [String: String?]) -> [UnsafeMutablePointer<CChar>?] {
        guard var next = _NSGetEnviron().pointee else { return [] }
        var kept: [UnsafeMutablePointer<CChar>?] = []
        while let entry = next.pointee {
            let name = String(cString: entry).utf8.prefix { $0 != UInt8(ascii: "=") }
            if variables.index(forKey: String(Substring(name))) == nil { kept.append(strdup(entry)) }
            next += 1
        }
        return kept
    }

    /// A C array of `strings`, ended by a null.
    private static func list(_ strings: [UnsafeMutablePointer<CChar>?]) -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?> {
        let list = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: strings.count + 1)
        list.initialize(repeating: nil, count: strings.count + 1)
        for (index, string) in strings.enumerated() { list[index] = string }
        return list
    }
}
