import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
#if canImport(FoundationXML)
import FoundationXML
#endif

/// One CI build of the config repo, published there as a GitHub release
/// with the firmware .zip attached (see the README for the workflow job).
public struct Build: Identifiable, Hashable, Sendable {
    public let id: Int
    /// The release's name: "<branch> · <commit subject>".
    public let title: String
    /// The config repo's CI run that built it, from the release's tag
    /// ("build-<number>"); nil for a tag of another shape.
    public let number: Int?
    public let date: Date
    /// Built from the default branch (other branches publish prereleases).
    public let main: Bool
    public let zip: URL
    /// The commit it was built from (the release's target), if known.
    public let commit: String?

    public init(id: Int, title: String, number: Int? = nil, date: Date, main: Bool, zip: URL, commit: String? = nil) {
        self.id = id
        self.title = title
        self.number = number
        self.date = date
        self.main = main
        self.zip = zip
        self.commit = commit
    }
}

extension Build {
    /// As the list of builds shows it: "203 · main · Subject".
    public var label: String {
        guard let number, title != "build-\(number)" else { return title }
        return "\(number) · \(title)"
    }
}

/// A commit in the config repo with a "settings-reset/<why>" tag: a build
/// that contains it wants a settings reset on each device that hasn't had
/// one for it yet.
public struct ResetTag: Hashable, Sendable {
    /// "settings-reset/dongle-central"
    public let name: String
    public let commit: String

    public init(name: String, commit: String) {
        self.name = name
        self.commit = commit
    }

    /// "dongle central" (empty for a bare "settings-reset/").
    public var why: String {
        String(name.dropFirst(Builds.resetTagPrefix.count))
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
    }
}

/// The builds on offer, and why the list may be missing the newest of them.
public struct BuildList: Sendable {
    public let builds: [Build]
    /// Nil when the list came from GitHub's API just now; otherwise what went
    /// wrong and where the list came from instead.
    public let note: String?

    public init(builds: [Build], note: String? = nil) {
        self.builds = builds
        self.note = note
    }
}

/// GitHub's allowance of API requests is used up (60 an hour without a
/// login, shared by everything on the network) until `until`.
public struct RateLimited: LocalizedError, Sendable {
    public let until: Date

    public var errorDescription: String? {
        let time = DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short)
        return "GitHub's limit on requests from this network is used up until \(time)."
    }
}

public enum Builds {
    /// The number in a release tag "build-<number>", as the config repo's
    /// release job names them.
    public static func number(inTag tag: String) -> Int? {
        guard tag.hasPrefix("build-") else { return nil }
        return Int(tag.dropFirst("build-".count))
    }

    /// The config repo asked for when none is set, as "owner/name".
    public static let defaultRepo = "russwinch/zmk-config"

    public static func listURL(repo: String) -> URL {
        URL(string: "https://api.github.com/repos/\(repo)/releases?per_page=30")!
    }

    /// The builds in GitHub's "list releases" answer, newest first. Drafts
    /// and releases with no .zip attached are left out. A release's firmware
    /// is its `firmware.zip`, or its first .zip when none is named that.
    public static func parse(_ data: Data) throws -> [Build] {
        struct Release: Decodable {
            struct Asset: Decodable {
                let name: String
                let browser_download_url: URL
            }
            let id: Int
            let name: String?
            let tag_name: String
            let target_commitish: String?
            let draft: Bool
            let prerelease: Bool
            let published_at: Date?
            let created_at: Date
            let assets: [Asset]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([Release].self, from: data)
            .compactMap { release -> Build? in
                guard !release.draft,
                    let asset = release.assets.first(where: { $0.name.lowercased() == "firmware.zip" })
                        ?? release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
                else { return nil }
                let name = release.name ?? ""
                return Build(
                    id: release.id,
                    title: name.isEmpty ? release.tag_name : name,
                    number: number(inTag: release.tag_name),
                    date: release.published_at ?? release.created_at,
                    main: !release.prerelease,
                    zip: asset.browser_download_url,
                    commit: release.target_commitish.flatMap(isCommit))
            }
            .sorted { $0.date > $1.date }
    }

    /// The builds the list offers: all of them, or only main's.
    public static func shown(_ builds: [Build], branches: Bool) -> [Build] {
        branches ? builds : builds.filter(\.main)
    }

    /// A full commit hash (a release's target can also be a branch name).
    static func isCommit(_ text: String) -> String? {
        text.count == 40 && text.allSatisfy(\.isHexDigit) ? text : nil
    }

    // MARK: Settings resets

    public static let resetTagPrefix = "settings-reset/"

    /// The repo's reset tags. Only lightweight tags (plain `git tag`) are
    /// read: an annotated one points at a tag object, not a commit.
    public static func parseResetTags(_ data: Data) throws -> [ResetTag] {
        struct Ref: Decodable {
            struct Object: Decodable {
                let sha: String
                let type: String
            }
            let ref: String
            let object: Object
        }
        return try JSONDecoder().decode([Ref].self, from: data).compactMap { ref in
            guard ref.object.type == "commit", ref.ref.hasPrefix("refs/tags/" + resetTagPrefix) else { return nil }
            return ResetTag(name: String(ref.ref.dropFirst("refs/tags/".count)), commit: ref.object.sha)
        }
    }

    /// The repo's reset tags, or the last ones read when GitHub can't be asked.
    public static func resetTags(repo: String, cache: URL? = nil) async throws -> [ResetTag] {
        let url = URL(string: "https://api.github.com/repos/\(repo)/git/matching-refs/tags/\(resetTagPrefix)")!
        let kept = try? (cache ?? cacheFolder()).appendingPathComponent(cacheName(repo, "reset-tags"))
        do {
            let data = try await fetch(request(url))
            let tags = try parseResetTags(data)
            if let kept { try? data.write(to: kept, options: .atomic) }
            return tags
        } catch {
            guard let kept, let tags = try? parseResetTags(Data(contentsOf: kept)) else { throw error }
            return tags
        }
    }

    /// From GitHub's "compare two commits" answer for base...head: is base
    /// part of head's history?
    public static func isAncestor(compared data: Data) throws -> Bool {
        struct Comparison: Decodable { let status: String }
        let status = try JSONDecoder().decode(Comparison.self, from: data).status
        return status == "ahead" || status == "identical"
    }

    /// Whether `build` (a commit) was built with `commit` in its history.
    public static func contains(_ commit: String, build: String, repo: String) async throws -> Bool {
        let url = URL(string: "https://api.github.com/repos/\(repo)/compare/\(commit)...\(build)?per_page=1")!
        return try isAncestor(compared: try await fetch(request(url)))
    }

    /// The builds, from GitHub's API. When that fails (its hourly limit, say)
    /// they come from the repo's releases feed instead, which isn't counted
    /// against the limit, and failing that from the last list that loaded.
    public static func list(repo: String, cache: URL? = nil) async throws -> BuildList {
        let kept = try? (cache ?? cacheFolder()).appendingPathComponent(cacheName(repo, "releases"))
        let problem: Error
        do {
            let data = try await fetch(request(listURL(repo: repo)))
            let builds: [Build]
            do { builds = try parse(data) } catch is DecodingError {
                throw FlashError.tool("Couldn't read the list of builds from \(repo).")
            }
            if let kept { try? data.write(to: kept, options: .atomic) }
            return BuildList(builds: builds)
        } catch {
            problem = error
        }
        let keptBuilds = kept.flatMap { try? parse(Data(contentsOf: $0)) } ?? []
        var feedRequest = URLRequest(url: feedURL(repo: repo), cachePolicy: .reloadIgnoringLocalCacheData)
        feedRequest.setValue("application/atom+xml", forHTTPHeaderField: "Accept")
        if let feed = try? parseFeed(try await fetch(feedRequest), repo: repo), !feed.isEmpty {
            return BuildList(builds: merge(feed: feed, kept: keptBuilds),
                             note: "\(problem.localizedDescription) These builds are from the releases page.")
        }
        if let kept, !keptBuilds.isEmpty {
            let modified = (try? FileManager.default.attributesOfItem(atPath: kept.path)[.modificationDate]) as? Date
            let when = modified.map { " as of " + DateFormatter.localizedString(from: $0, dateStyle: .short, timeStyle: .short) } ?? ""
            return BuildList(builds: keptBuilds, note: "\(problem.localizedDescription) Showing the builds\(when).")
        }
        throw problem
    }

    // MARK: The releases feed

    public static func feedURL(repo: String) -> URL {
        URL(string: "https://github.com/\(repo)/releases.atom")!
    }

    /// The builds in a repo's releases feed (its newest few), newest first.
    /// The feed doesn't say which file is attached, which commit was built,
    /// or whether it is a prerelease, so it is taken to be `firmware.zip`,
    /// the commit is unknown, and the branch is read from the name
    /// ("<branch> · <subject>").
    public static func parseFeed(_ data: Data, repo: String) throws -> [Build] {
        let reader = FeedReader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse() else { throw FlashError.tool("Couldn't read the releases feed of \(repo).") }
        let dates = ISO8601DateFormatter()
        return reader.entries.compactMap { entry -> Build? in
            guard let range = entry.link.range(of: "/releases/tag/"),
                let date = dates.date(from: entry.updated.trimmingCharacters(in: .whitespacesAndNewlines))
            else { return nil }
            let encodedTag = String(entry.link[range.upperBound...])
            let tag = encodedTag.removingPercentEncoding ?? encodedTag
            guard !tag.isEmpty,
                let zip = URL(string: "https://github.com/\(repo)/releases/download/\(encodedTag)/firmware.zip")
            else { return nil }
            let title = entry.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let branch = title.range(of: " · ").map { String(title[..<$0.lowerBound]) }
            let number = number(inTag: tag)
            return Build(
                id: number ?? stableID(tag), title: title.isEmpty ? tag : title, number: number,
                date: date, main: branch == nil || branch == "main", zip: zip)
        }
        .sorted { $0.date > $1.date }
    }

    /// The feed's builds, each replaced by the same build from the last full
    /// list where there is one (that knows its file, commit and branch).
    public static func merge(feed: [Build], kept: [Build]) -> [Build] {
        let known = Dictionary(kept.compactMap { build in build.number.map { ($0, build) } }) { first, _ in first }
        return feed.map { build in build.number.flatMap { known[$0] } ?? build }
    }

    /// The same number for the same tag at every launch (unlike `hashValue`).
    static func stableID(_ text: String) -> Int {
        Int(text.utf8.reduce(UInt32(5381)) { ($0 &<< 5) &+ $0 &+ UInt32($1) })
    }

    private final class FeedReader: NSObject, XMLParserDelegate {
        struct Entry {
            var title = ""
            var updated = ""
            var link = ""
        }
        var entries: [Entry] = []
        private var entry: Entry?
        private var element = ""

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
                    qualifiedName: String?, attributes: [String: String] = [:]) {
            element = name
            if name == "entry" {
                entry = Entry()
            } else if name == "link", entry != nil, let href = attributes["href"], (attributes["rel"] ?? "alternate") == "alternate" {
                entry?.link = href
            }
        }

        func parser(_ parser: XMLParser, foundCharacters text: String) {
            switch element {
            case "title": entry?.title += text
            case "updated": entry?.updated += text
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            element = ""
            if name == "entry", let entry {
                entries.append(entry)
                self.entry = nil
            }
        }
    }

    /// A file in the cache folder for one repo's answer.
    static func cacheName(_ repo: String, _ what: String) -> String {
        "\(what)-\(repo.replacingOccurrences(of: "/", with: "-")).json"
    }

    /// The build's .zip on this Mac, downloading it unless it is already here.
    public static func download(_ build: Build, into folder: URL? = nil) async throws -> URL {
        let folder = try folder ?? cacheFolder()
        let file = folder.appendingPathComponent("build-\(build.id).zip")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        let data = try await fetch(URLRequest(url: build.zip))
        try data.write(to: file, options: .atomic)
        return file
    }

    static func cacheFolder() throws -> URL {
        let folder = try FileManager.default
            .url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("keyboard-writer")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A GitHub API request.
    static func request(_ url: URL) -> URLRequest {
        // GitHub lets its answers be kept for a minute, which would hide a new build.
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Not needed for a public repo, but GitHub allows far more requests
        // an hour with one than without (CI's shared machines need that).
        if let token = ProcessInfo.processInfo.environment["GITHUB_TOKEN"], !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// When GitHub's API limit runs out, nothing more is asked of the API
    /// until it resets: each request refused would only push that further off.
    public static var limitedUntil: Date? { limit.until }
    private static let limit = Limit()

    private final class Limit: @unchecked Sendable {
        private let lock = NSLock()
        private var date: Date?

        var until: Date? {
            lock.lock()
            defer { lock.unlock() }
            guard let date, date > Date() else { return nil }
            return date
        }

        func set(_ until: Date) {
            lock.lock()
            date = until
            lock.unlock()
        }
    }

    /// When an answer says GitHub's API limit has run out: until the time it
    /// gives, or a quarter of an hour when it gives none. Nil for any other answer.
    public static func limitReset(status: Int, header: (String) -> String?, now: Date = Date()) -> Date? {
        let retryAfter = header("Retry-After").flatMap(TimeInterval.init)
        let remaining = header("X-RateLimit-Remaining")
        guard status == 429 || (status == 403 && (remaining == "0" || retryAfter != nil)) else { return nil }
        if let retryAfter { return now.addingTimeInterval(retryAfter) }
        if let reset = header("X-RateLimit-Reset").flatMap(TimeInterval.init) {
            return max(Date(timeIntervalSince1970: reset), now.addingTimeInterval(60))
        }
        return now.addingTimeInterval(15 * 60)
    }

    /// (URLSession's own async calls aren't in every Linux Foundation.)
    static func fetch(_ request: URLRequest) async throws -> Data {
        let host = request.url?.host ?? "the server"
        let api = host == "api.github.com"
        if api, let until = limit.until { throw RateLimited(until: until) }
        return try await withCheckedThrowingContinuation { continuation in
            URLSession.shared.dataTask(with: request) { data, response, error in
                let http = response as? HTTPURLResponse
                if let error {
                    continuation.resume(throwing: FlashError.tool("Couldn't reach \(host): \(error.localizedDescription)"))
                } else if let http, http.statusCode != 200 {
                    if api, let until = limitReset(status: http.statusCode, header: { http.value(forHTTPHeaderField: $0) }) {
                        limit.set(until)
                        continuation.resume(throwing: RateLimited(until: until))
                    } else {
                        continuation.resume(throwing: FlashError.tool("\(host) said no (error \(http.statusCode))."))
                    }
                } else {
                    continuation.resume(returning: data ?? Data())
                }
            }.resume()
        }
    }
}
