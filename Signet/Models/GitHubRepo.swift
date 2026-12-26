import Foundation

/// A GitHub repository whose releases are tracked for new IPAs.
struct TrackedRepo: Codable, Identifiable, Hashable {
    var id = UUID()
    var owner: String
    var name: String
    var summary: String?
    var avatarURL: URL?
    var dateAdded = Date()

    /// Name of the IPA to use when a release has several (e.g. `UTM.ipa` vs `UTM-SE.ipa`).
    /// Version numbers in the name are ignored when matching. Nil picks the first IPA.
    var assetName: String?
    /// Words to look for in the IPA's name, used instead of `assetName`. See `AssetNameFilter`.
    var assetFilter: String?
    /// Releases with any of these words in their tag or title are left out. Separated by spaces or commas.
    var ignoredWords: String?
    var includePrereleases = false
    /// Download new releases into the library when they're found.
    var autoDownload = false
    /// The last IPA downloaded from this repo, so a deleted or failed download isn't fetched again automatically.
    var lastDownloadedURL: URL?
    /// The last release whose download failed or was cancelled. Automatic checks don't retry it.
    var failedDownloadURL: URL?

    // Signing defaults for apps downloaded from this repo
    var bundleID: String?
    var certificateID: UUID?

    var fullName: String { "\(owner)/\(name)" }

    /// What the IPA has to match, nil when any will do.
    var assetChoice: String? {
        AssetNameFilter(assetFilter) != nil ? assetFilter : assetName?.nonEmpty
    }

    /// The repo name, or the owner when the name is generic (`NeoFreeBird/app` shows as NeoFreeBird).
    var displayName: String {
        let generic: Set<String> = ["app", "apps", "ios", "ipa", "iphone", "mobile", "client", "release", "releases"]
        return generic.contains(name.lowercased()) ? owner : name
    }
    var webURL: URL { URL(string: "https://github.com/\(owner)/\(name)")! }

    /// Trimmed default bundle ID, nil when unset.
    var defaultBundleID: String? {
        let trimmed = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    init(owner: String, name: String) {
        self.owner = owner
        self.name = name
    }

    /// Decodes missing keys as defaults, so fields added later don't fail older saved repos.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        owner = try c.decode(String.self, forKey: .owner)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        avatarURL = try c.decodeIfPresent(URL.self, forKey: .avatarURL)
        dateAdded = try c.decodeIfPresent(Date.self, forKey: .dateAdded) ?? Date()
        assetName = try c.decodeIfPresent(String.self, forKey: .assetName)
        assetFilter = try c.decodeIfPresent(String.self, forKey: .assetFilter)
        ignoredWords = try c.decodeIfPresent(String.self, forKey: .ignoredWords)
        includePrereleases = try c.decodeIfPresent(Bool.self, forKey: .includePrereleases) ?? false
        autoDownload = try c.decodeIfPresent(Bool.self, forKey: .autoDownload) ?? false
        lastDownloadedURL = try c.decodeIfPresent(URL.self, forKey: .lastDownloadedURL)
        failedDownloadURL = try c.decodeIfPresent(URL.self, forKey: .failedDownloadURL)
        bundleID = try c.decodeIfPresent(String.self, forKey: .bundleID)
        certificateID = try c.decodeIfPresent(UUID.self, forKey: .certificateID)
    }
}

struct GitHubRelease: Codable, Hashable, Identifiable {
    var id: Int
    var tagName: String
    var name: String?
    var body: String?
    var draft: Bool
    var prerelease: Bool
    var publishedAt: Date?
    var htmlUrl: URL?
    var assets: [GitHubAsset]

    var title: String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? tagName : trimmed
    }

    var ipaAssets: [GitHubAsset] { assets.filter(\.isIPA) }
}

struct GitHubAsset: Codable, Hashable, Identifiable {
    var id: Int
    var name: String
    var size: Int64
    var browserDownloadUrl: URL

    var isIPA: Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        return ext == "ipa" || ext == "tipa"
    }
}

/// Picks an IPA by words in its name, ignoring case. Every word in an option has to match, `-word` must not, and
/// commas separate options tried in order: `sideloaded twitter, sideloaded -beta`.
struct AssetNameFilter {
    private struct Option {
        var required: [String] = []
        var excluded: [String] = []

        func matches(_ name: String) -> Bool {
            required.allSatisfy { name.localizedCaseInsensitiveContains($0) }
                && !excluded.contains { name.localizedCaseInsensitiveContains($0) }
        }
    }

    private let options: [Option]

    /// Nil when there's nothing to match.
    init?(_ text: String?) {
        options = (text ?? "").split(separator: ",").compactMap { part in
            var option = Option()
            for word in part.split(whereSeparator: \.isWhitespace) {
                if word.hasPrefix("-") {
                    if word.count > 1 { option.excluded.append(String(word.dropFirst())) }
                } else {
                    option.required.append(String(word))
                }
            }
            return option.required.isEmpty && option.excluded.isEmpty ? nil : option
        }
        if options.isEmpty { return nil }
    }

    func matches(_ name: String) -> Bool { options.contains { $0.matches(name) } }

    func firstMatch(in assets: [GitHubAsset]) -> GitHubAsset? {
        for option in options {
            if let match = assets.first(where: { option.matches($0.name) }) { return match }
        }
        return nil
    }
}

/// Last fetched releases for a repo, kept on disk so the ETag can skip unchanged responses.
struct GitHubReleaseCache: Codable {
    var releases: [GitHubRelease]
    /// The release GitHub labels Latest. Nil when it hasn't been fetched, 0 when the repo has none.
    var latestID: Int?
    /// That release as last fetched. It can be older than the ones in the list.
    var latest: GitHubRelease?
    var etag: String?
    var checkedAt: Date

    var allReleases: [GitHubRelease] {
        guard let latest else { return releases }
        return releases.filter { $0.id != latest.id } + [latest]
    }
}

enum GitHub {
    /// Signet's own repository. Tracking it fills in the bundle ID Signet is installed with, so signing an update
    /// installs it over the current copy and keeps its data.
    static let signetRepository = "and101/Signet"

    /// Accepts `owner/repo`, `github.com/owner/repo`, full URLs (with `.git`, `/releases`, …) and SSH remotes.
    static func parseRepository(_ input: String) -> (owner: String, name: String)? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("git@github.com:") {
            text = String(text.dropFirst("git@github.com:".count))
        } else if let range = text.range(of: "github.com/", options: .caseInsensitive) {
            text = String(text[range.upperBound...])
        } else if text.contains("://") {
            return nil // some other host
        }
        let parts = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 2 else { return nil }
        let owner = parts[0]
        var name = parts[1].components(separatedBy: CharacterSet(charactersIn: "?#")).first ?? ""
        if name.lowercased().hasSuffix(".git") { name = String(name.dropLast(4)) }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !owner.isEmpty, !name.isEmpty,
              owner.unicodeScalars.allSatisfy(allowed.contains),
              name.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return (owner, name)
    }

    /// Release downloads look like `https://github.com/{owner}/{repo}/releases/download/{tag}/{file}`.
    static func repository(ofDownloadURL url: String) -> (owner: String, name: String)? {
        guard let components = URLComponents(string: url),
              components.host?.lowercased() == "github.com" else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        guard parts.count >= 4, parts[2] == "releases", parts[3] == "download" else { return nil }
        return (parts[0], parts[1])
    }

    /// The tag and file name in a release download URL.
    static func download(ofURL url: String) -> (tag: String, file: String)? {
        guard repository(ofDownloadURL: url) != nil, let path = URLComponents(string: url)?.path else { return nil }
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 6, let file = parts.last else { return nil }
        return (parts[4..<(parts.count - 1)].joined(separator: "/"), file)
    }

    /// Picks the IPA matching the repo's filter or chosen name (ignoring version numbers), or the first IPA.
    /// Returns nil when a preference is set and nothing matches, so a different app isn't downloaded.
    static func chosenAsset(in release: GitHubRelease, for repo: TrackedRepo) -> GitHubAsset? {
        let ipas = release.ipaAssets
        if let filter = AssetNameFilter(repo.assetFilter) { return filter.firstMatch(in: ipas) }
        guard let preferred = repo.assetName, !preferred.isEmpty else { return ipas.first }
        if let exact = ipas.first(where: { $0.name.caseInsensitiveCompare(preferred) == .orderedSame }) {
            return exact
        }
        let key = assetKey(preferred)
        return ipas.first { assetKey($0.name) == key }
    }

    /// `MyApp_v1.2.3.ipa` → `myapp_#.ipa`, so a renamed-per-version asset still matches.
    static func assetKey(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: #"v?\d+(\.\d+)*"#, with: "#", options: .regularExpression)
    }

    /// Whether an app downloaded from `url` came from `repo`. When the repo follows one of several IPAs,
    /// only that IPA counts, so a sibling app (e.g. UTM SE next to UTM) doesn't get its signing defaults.
    static func isDownload(_ url: String, from repo: TrackedRepo) -> Bool {
        guard let parsed = repository(ofDownloadURL: url),
              parsed.owner.caseInsensitiveCompare(repo.owner) == .orderedSame,
              parsed.name.caseInsensitiveCompare(repo.name) == .orderedSame else { return false }
        return isChosenAsset(url, of: repo)
    }

    /// Whether the file at a download URL is the IPA the repo follows. Doesn't check that it came from the repo.
    static func isChosenAsset(_ url: String, of repo: TrackedRepo) -> Bool {
        let file = URL(string: url)?.lastPathComponent.removingPercentEncoding ?? ""
        if let filter = AssetNameFilter(repo.assetFilter) { return filter.matches(file) }
        guard let preferred = repo.assetName, !preferred.isEmpty else { return true }
        return assetKey(file) == assetKey(preferred)
    }

    enum UpdateState: Equatable {
        /// The newest release is in the library or was already downloaded.
        case upToDate
        /// An older release was downloaded before.
        case updateAvailable
        /// Nothing from this repo has been downloaded yet.
        case notDownloaded
        /// No release has a matching IPA.
        case noIPA
    }

    /// - Parameters:
    ///   - latest: download URL of the newest matching IPA.
    ///   - lastDownloaded: the repo's last downloaded IPA.
    ///   - inLibrary: whether the newest IPA is in the library.
    ///   - hasOlderInLibrary: whether any app from this repo is in the library.
    ///   - hasNewer: whether something newer was already downloaded, like a pre-release picked by hand.
    static func updateState(latest: URL?, lastDownloaded: URL?, inLibrary: Bool, hasOlderInLibrary: Bool,
                            hasNewer: Bool = false) -> UpdateState {
        guard let latest else { return .noIPA }
        if inLibrary || hasNewer || lastDownloaded == latest { return .upToDate }
        return lastDownloaded != nil || hasOlderInLibrary ? .updateAvailable : .notDownloaded
    }

    /// Auto-download fetches each new release once; deleting it from the library doesn't bring it back, and a
    /// release that failed to download or import isn't retried until a newer one comes out.
    static func shouldAutoDownload(_ repo: TrackedRepo, latest: URL?, inLibrary: Bool) -> Bool {
        guard repo.autoDownload, let latest else { return false }
        return !inLibrary && repo.lastDownloadedURL != latest && repo.failedDownloadURL != latest
    }

    /// Releases worth showing for a repo, newest first.
    static func visibleReleases(_ releases: [GitHubRelease], for repo: TrackedRepo) -> [GitHubRelease] {
        releases
            .filter { !$0.draft && (repo.includePrereleases || !$0.prerelease) && !$0.ipaAssets.isEmpty && !isIgnored($0, by: repo) }
            .sorted { ($0.publishedAt ?? .distantPast) > ($1.publishedAt ?? .distantPast) }
    }

    static func isIgnored(_ release: GitHubRelease, by repo: TrackedRepo) -> Bool {
        (repo.ignoredWords ?? "").split { $0 == "," || $0.isWhitespace }.contains { word in
            release.tagName.localizedCaseInsensitiveContains(word) || release.title.localizedCaseInsensitiveContains(word)
        }
    }

    /// The version in a tag (`v5.0.9-2` is 5.0.9, `v6-rc1` is v6), nil for tags like `nightly`.
    static func version(ofTag tag: String) -> String? {
        guard let range = tag.range(of: #"\d+(\.\d+)+|^[vV]?\d+(?=$|[-+_])"#, options: .regularExpression) else { return nil }
        return String(tag[range])
    }

    /// Nil when the versions say nothing about which is newer: a tag without one, or a project that switched between
    /// dates and version numbers (`2024.10` and `1.0`).
    static func compareVersions(_ release: GitHubRelease, _ other: GitHubRelease) -> ComparisonResult? {
        guard let version = version(ofTag: release.tagName), let otherVersion = self.version(ofTag: other.tagName) else { return nil }
        func looksLikeDate(_ version: String) -> Bool {
            (Int(version.drop { !$0.isNumber }.prefix { $0.isNumber }) ?? .max) >= 1000
        }
        guard looksLikeDate(version) == looksLikeDate(otherVersion) else { return nil }
        return SourceUpdates.compare(version, otherVersion)
    }

    private static func isLater(_ release: GitHubRelease, than other: GitHubRelease) -> Bool {
        release.publishedAt ?? .distantPast > other.publishedAt ?? .distantPast
    }

    /// Whether a release has a higher version, or the same or an unclear one and a later date. Projects can keep an
    /// old version going next to the new one, so v6.12.0 released a minute after v7.5.0 isn't newer.
    static func isNewer(_ release: GitHubRelease, than other: GitHubRelease) -> Bool {
        switch compareVersions(release, other) {
        case .orderedDescending: true
        case .orderedAscending: false
        default: isLater(release, than: other)
        }
    }

    /// The release to follow, among those with the repo's chosen IPA: the one GitHub labels Latest, or the newest
    /// when that one doesn't have the IPA. With pre-releases on, one published since that's also newer comes first.
    static func latest(in releases: [GitHubRelease], for repo: TrackedRepo, latestID: Int? = nil)
        -> (release: GitHubRelease, asset: GitHubAsset)? {
        typealias Match = (release: GitHubRelease, asset: GitHubAsset)
        let matches: [Match] = visibleReleases(releases, for: repo).compactMap { release in
            chosenAsset(in: release, for: repo).map { (release, $0) }
        }
        func newest(_ matches: [Match]) -> Match? {
            matches.dropFirst().reduce(matches.first) { best, next in
                best.map { compareVersions(next.release, $0.release) } == .orderedDescending ? next : best
            }
        }
        let stable = matches.filter { !$0.release.prerelease }
        let best = stable.first { $0.release.id == latestID } ?? newest(stable)
        let prereleases = matches.filter { match in
            match.release.prerelease
                && best.map { isLater(match.release, than: $0.release) && isNewer(match.release, than: $0.release) } ?? true
        }
        return newest(prereleases) ?? best
    }

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Decodes a releases response, skipping malformed entries.
    static func decodeReleases(_ data: Data) throws -> [GitHubRelease] {
        try decoder.decode([Lossy<GitHubRelease>].self, from: data).compactMap(\.value)
    }
}
