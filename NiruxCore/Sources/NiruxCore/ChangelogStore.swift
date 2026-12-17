import Foundation

/// The nightlies' changelog, published beside the appcast: read from its
/// copy on disk at once, fetched again when asked.
@MainActor
public final class ChangelogStore {
    public typealias Loader = @Sendable (URL) async throws -> Data

    /// changelog.json, beside the appcast.
    public let url: URL
    /// The repository the nightlies come from: "https://github.com/owner/name".
    public let repository: URL
    public private(set) var changelog: Changelog?
    /// Why the last fetch failed; nil once one succeeds.
    public private(set) var failure: String?
    /// A fetch succeeded since launch: `changelog` is the published one,
    /// not the copy an earlier launch kept.
    public private(set) var hasFetched = false
    public var isRefreshing: Bool { fetch != nil }
    private let cache: URL
    private let load: Loader
    private let onChange: @MainActor () -> Void
    private var fetch: Task<Void, Never>?

    /// Nil for a feed that isn't a GitHub release's appcast.
    public init?(feed: String?, cache: URL, load: @escaping Loader = ChangelogStore.download, onChange: @escaping @MainActor () -> Void) {
        guard let feed, let feedURL = URL(string: feed), feedURL.host == "github.com" else { return nil }
        let path = feedURL.pathComponents
        guard path.count > 3, path[3] == "releases" else { return nil }
        url = feedURL.deletingLastPathComponent().appendingPathComponent("changelog.json")
        repository = URL(string: "https://github.com/\(path[1])/\(path[2])")!
        self.cache = cache
        self.load = load
        self.onChange = onChange
        changelog = (try? Data(contentsOf: cache)).flatMap { try? JSONDecoder().decode(Changelog.self, from: $0) }
    }

    public func pullRequestURL(_ number: Int) -> URL {
        repository.appendingPathComponent("pull/\(number)")
    }

    public func build(pullRequestAt url: String) -> Int? {
        guard let number = number(ofPullRequestAt: url) else { return nil }
        return changelog?.entries.first(where: { $0.pullRequest == number })?.build
    }

    /// Where a merged pull request stands against the running nightly.
    public enum Shipping: Equatable, CaseIterable, Sendable {
        case inYourBuild, inNewerNightly

        public var words: String { self == .inYourBuild ? "in your build" : "in a newer nightly" }
    }

    /// Nil for a pull request of another repository, one the changelog
    /// doesn't list (yet), or a build that isn't a nightly.
    public func shipping(ofPullRequestAt url: String, installedBuild: Int) -> Shipping? {
        guard Changelog.date(ofBuild: installedBuild) != nil, let build = build(pullRequestAt: url)
        else { return nil }
        return build <= installedBuild ? .inYourBuild : .inNewerNightly
    }

    /// Whether a nightly holds the pull request, whatever build runs; nil for another repository's, which none will.
    /// One merged before the oldest build listed has left the changelog, not the nightlies.
    public func carries(pullRequestAt url: String, mergedAt: Date? = nil) -> Bool? {
        number(ofPullRequestAt: url).map { number in
            let entries = changelog?.entries ?? []
            let oldest = entries.map(\.build).min().flatMap(Changelog.date(ofBuild:))
            return entries.contains { $0.pullRequest == number } || (mergedAt ?? .distantFuture) < (oldest ?? .distantPast)
        }
    }

    /// Nil for a pull request of another repository than the nightlies'.
    private func number(ofPullRequestAt url: String) -> Int? {
        let prefix = repository.absoluteString + "/pull/"
        return url.hasPrefix(prefix) ? Int(url.dropFirst(prefix.count)) : nil
    }

    /// Fetches the published changelog, one fetch at a time, and keeps it on
    /// disk; `onChange` follows either way.
    @discardableResult
    public func refresh() -> Task<Void, Never> {
        if let fetch { return fetch }
        let started = Task { [url, load, cache] in
            do {
                let data = try await load(url)
                changelog = try JSONDecoder().decode(Changelog.self, from: data)
                failure = nil
                hasFetched = true
                try? data.write(to: cache, options: .atomic)
            } catch {
                failure = error.localizedDescription
            }
            fetch = nil
            onChange()
        }
        fetch = started
        return started
    }

    struct Unpublished: LocalizedError {
        let status: Int
        var errorDescription: String? {
            status == 404 ? "No changelog is published yet." : "GitHub answered \(status)."
        }
    }

    @Sendable
    public static func download(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Unpublished(status: status) }
        return data
    }
}
