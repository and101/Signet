import Foundation
import Observation

/// GitHub repositories tracked for new IPA releases.
@MainActor @Observable
final class GitHubStore {
    private(set) var repos: [TrackedRepo] = []
    private(set) var caches: [UUID: GitHubReleaseCache] = [:]
    private(set) var errors: [UUID: String] = [:]
    private(set) var loading: Set<UUID> = []
    /// The repo whose filters are being typed. It isn't auto-downloaded until they're finished.
    var editingFiltersID: UUID?
    /// Repos being checked by hand, which also asks for the Latest label.
    @ObservationIgnored private var manualChecks: Set<UUID> = []

    /// Unauthenticated GitHub API calls are limited to 60 an hour, so automatic checks are spaced out.
    static let automaticRefreshInterval: TimeInterval = 30 * 60

    private let file = JSONFile<[TrackedRepo]>("github-repos.json")
    private let cacheFile = JSONFile<[UUID: GitHubReleaseCache]>("github-releases.json")
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
        repos = file.load() ?? []
        caches = (cacheFile.load() ?? [:]).filter { id, _ in repos.contains { $0.id == id } }
    }

    func repo(_ id: UUID?) -> TrackedRepo? { repos.first { $0.id == id } }

    /// The tracked repo an app was downloaded from, if any. Signed copies keep the original download URL.
    func repo(for app: LibraryApp) -> TrackedRepo? {
        guard let sourceURL = app.sourceURL else { return nil }
        return repos.first { isDownload(sourceURL, from: $0) }
    }

    /// Whether an app downloaded from `url` is the IPA `repo` follows.
    func isDownload(_ url: String, from repo: TrackedRepo) -> Bool {
        guard let source = GitHub.repository(ofDownloadURL: url) else { return false }
        let name = "\(source.owner)/\(source.name)"
        if name.caseInsensitiveCompare(repo.fullName) != .orderedSame {
            // After a rename, GitHub's download links use the new name.
            guard let asset = allReleases(of: repo).lazy.compactMap(\.assets.first).first,
                  let current = GitHub.repository(ofDownloadURL: asset.browserDownloadUrl.absoluteString),
                  name.caseInsensitiveCompare("\(current.owner)/\(current.name)") == .orderedSame else { return false }
        }
        return isChosenAsset(url, of: repo)
    }

    /// A filter can match several IPAs in a release. Only the one it picks counts.
    private func isChosenAsset(_ url: String, of repo: TrackedRepo) -> Bool {
        guard GitHub.isChosenAsset(url, of: repo) else { return false }
        guard AssetNameFilter(repo.assetFilter) != nil, let download = GitHub.download(ofURL: url),
              let release = allReleases(of: repo).first(where: { $0.tagName == download.tag }),
              release.assets.contains(where: { $0.name == download.file }) else { return true }
        return GitHub.chosenAsset(in: release, for: repo)?.name == download.file
    }

    /// Every release known for the repo, including ones that aren't shown.
    private func allReleases(of repo: TrackedRepo) -> [GitHubRelease] { caches[repo.id]?.allReleases ?? [] }

    /// The release a download came from. If it isn't known any more, the URL still says which version it was.
    private func release(ofDownload url: String, of repo: TrackedRepo) -> GitHubRelease? {
        guard let tag = GitHub.download(ofURL: url)?.tag else { return nil }
        return allReleases(of: repo).first { $0.tagName == tag }
            ?? GitHubRelease(id: 0, tagName: tag, draft: false, prerelease: false, assets: [])
    }

    func releases(for repo: TrackedRepo) -> [GitHubRelease] {
        GitHub.visibleReleases(allReleases(of: repo), for: repo)
    }

    /// Whether the repo has releases to show, but every one of them is ignored.
    func ignoresEverything(_ repo: TrackedRepo) -> Bool {
        var all = repo
        all.ignoredWords = nil
        return releases(for: repo).isEmpty && !releases(for: all).isEmpty
    }

    func latest(for repo: TrackedRepo) -> (release: GitHubRelease, asset: GitHubAsset)? {
        GitHub.latest(in: allReleases(of: repo), for: repo, latestID: caches[repo.id]?.latestID)
    }

    /// IPA names offered when choosing which one to track, spelled as in the latest release.
    func assetNames(for repo: TrackedRepo) -> [String] {
        var seen = Set<String>()
        let latest = latest(for: repo).map { [$0.release] } ?? []
        return (latest + releases(for: repo).prefix(3)).flatMap(\.ipaAssets).map(\.name)
            .filter { seen.insert(GitHub.assetKey($0)).inserted }
    }

    /// Keep the update visible while its download is in progress.
    func isInLibrary(_ asset: GitHubAsset, library: LibraryStore) -> Bool {
        let url = asset.browserDownloadUrl
        return library.apps.contains { $0.sourceURL == url.absoluteString }
    }

    /// Copies the followed release can replace. Going from an ignored v7 to v6 isn't an update, so v7 doesn't count.
    private func isReplaceable(_ url: String, by latest: GitHubRelease?, of repo: TrackedRepo) -> Bool {
        guard let latest, let release = release(ofDownload: url, of: repo), GitHub.isIgnored(release, by: repo) else { return true }
        return GitHub.compareVersions(release, latest) != .orderedDescending
    }

    private func copies(of repo: TrackedRepo, in apps: [LibraryApp]) -> [LibraryApp] {
        let latest = latest(for: repo)?.release
        return apps.filter { app in
            app.sourceURL.map { isDownload($0, from: repo) && isReplaceable($0, by: latest, of: repo) } ?? false
        }
    }

    func status(of repo: TrackedRepo, in library: LibraryStore) -> GitHub.UpdateState {
        status(of: repo, apps: library.apps)
    }

    func status(of repo: TrackedRepo, apps: [LibraryApp]) -> GitHub.UpdateState {
        guard let latest = latest(for: repo) else { return .noIPA }
        let url = latest.asset.browserDownloadUrl
        // After switching to another of the repo's IPAs, the last download says nothing about the new one.
        let lastDownloaded = repo.lastDownloadedURL.flatMap {
            $0 == url || isChosenAsset($0.absoluteString, of: repo) && isReplaceable($0.absoluteString, by: latest.release, of: repo) ? $0 : nil
        }
        let copies = copies(of: repo, in: apps).compactMap(\.sourceURL)
        let downloaded = copies + [lastDownloaded?.absoluteString].compactMap { $0 }
        return GitHub.updateState(
            latest: url,
            lastDownloaded: lastDownloaded,
            // The tag and file name still match after the repo is renamed.
            inLibrary: apps.contains { $0.sourceURL == url.absoluteString } || downloaded.contains {
                GitHub.download(ofURL: $0).map { $0.tag == latest.release.tagName && $0.file == latest.asset.name } ?? false
            },
            hasOlderInLibrary: !copies.isEmpty,
            hasNewer: downloaded.contains {
                release(ofDownload: $0, of: repo).map { GitHub.isNewer($0, than: latest.release) } ?? false
            }
        )
    }

    func updateCount(in library: LibraryStore) -> Int {
        updates(in: library).count
    }

    /// Tracked repos with a newer release than the copy in the library, for the Library's Updates list.
    func updates(in library: LibraryStore) -> [GitHubUpdate] { updates(apps: library.apps) }

    func updates(apps: [LibraryApp]) -> [GitHubUpdate] {
        repos.compactMap { repo in
            guard status(of: repo, apps: apps) == .updateAvailable, let latest = latest(for: repo) else { return nil }
            let local = copies(of: repo, in: apps)
                .max { SourceUpdates.compare($0.version, $1.version) == .orderedAscending }
            return GitHubUpdate(repo: repo, release: latest.release, asset: latest.asset, local: local)
        }
    }

    // MARK: - Editing

    @discardableResult
    func add(_ input: String) async throws -> TrackedRepo {
        guard let parsed = GitHub.parseRepository(input) else {
            throw AppError("Enter a repo like owner/repo, or its GitHub link.")
        }
        let info = try await fetchRepository(owner: parsed.owner, name: parsed.name)
        // Use GitHub's spelling so download URLs match regardless of how the repo was typed.
        guard !repos.contains(where: { $0.fullName.caseInsensitiveCompare(info.fullName) == .orderedSame }) else {
            throw AppError("\(info.fullName) is already tracked.")
        }
        let parts = info.fullName.split(separator: "/").map(String.init)
        var repo = TrackedRepo(owner: parts.first ?? parsed.owner, name: parts.count > 1 ? parts[1] : parsed.name)
        repo.summary = info.description
        repo.avatarURL = info.owner?.avatarUrl
        if repo.fullName.caseInsensitiveCompare(GitHub.signetRepository) == .orderedSame {
            repo.bundleID = Bundle.main.bundleIdentifier
        }
        repos.append(repo)
        save()
        await refresh(repo)
        return repo
    }

    /// Adds repos restored from a backup, skipping ones already tracked. Their releases are fetched on the next check.
    @discardableResult
    func restore(_ restored: [TrackedRepo]) -> Int {
        let new = restored.filter { repo in
            !repos.contains { $0.id == repo.id || $0.fullName.caseInsensitiveCompare(repo.fullName) == .orderedSame }
        }
        guard !new.isEmpty else { return 0 }
        repos.append(contentsOf: new)
        save()
        return new.count
    }

    func update(_ repo: TrackedRepo) {
        guard let index = repos.firstIndex(where: { $0.id == repo.id }), repos[index] != repo else { return }
        repos[index] = repo
        save()
    }

    func delete(_ id: UUID) {
        repos.removeAll { $0.id == id }
        caches[id] = nil
        errors[id] = nil
        save()
        cacheFile.save(caches)
    }

    // MARK: - Checking for releases

    /// Fetches releases, then downloads the newest IPA when the repo auto-downloads and the library lacks it.
    func refresh(_ repo: TrackedRepo, library: LibraryStore? = nil, automatic: Bool = false) async {
        if !automatic { manualChecks.insert(repo.id) }
        guard !loading.contains(repo.id) else { return }
        loading.insert(repo.id)
        defer {
            loading.remove(repo.id)
            manualChecks.remove(repo.id)
        }
        do {
            let cached = caches[repo.id]
            let (fetched, etag) = try await fetchReleases(of: repo, etag: cached?.releases.isEmpty == false ? cached?.etag : nil)
            let releases = fetched ?? cached?.releases ?? []
            var latestID = cached?.latestID
            var latest = cached?.latest
            // The list doesn't say which release is labelled Latest. To save requests, automatic checks only ask when
            // the list changed.
            if releases.isEmpty {
                (latestID, latest) = (nil, nil)
            } else if fetched != nil || latestID == nil || manualChecks.contains(repo.id) {
                latest = try await fetchLatestRelease(of: repo)
                latestID = latest?.id ?? 0
            }
            guard self.repo(repo.id) != nil else { return } // deleted meanwhile
            caches[repo.id] = GitHubReleaseCache(releases: releases, latestID: latestID, latest: latest, etag: etag ?? cached?.etag, checkedAt: Date())
            errors[repo.id] = nil
            cacheFile.save(caches)
        } catch {
            if self.repo(repo.id) != nil { errors[repo.id] = error.localizedDescription }
            return
        }
        if let library { autoDownloadIfNeeded(repo.id, library: library) }
    }

    /// Checks every repo. Without `force`, skips repos checked within `automaticRefreshInterval`.
    func refreshAll(force: Bool = false, library: LibraryStore? = nil) async {
        let due = repos.filter { repo in
            force || (caches[repo.id]?.checkedAt).map { Date().timeIntervalSince($0) >= Self.automaticRefreshInterval } ?? true
        }
        await withTaskGroup(of: Void.self) { group in
            for repo in due {
                group.addTask { await self.refresh(repo, library: library, automatic: !force) }
            }
        }
    }

    func download(_ asset: GitHubAsset, from release: GitHubRelease, of repo: TrackedRepo, library: LibraryStore,
                  onImported: ((LibraryApp) -> Void)? = nil) {
        let repoID = repo.id
        library.download(from: asset.browserDownloadUrl, name: "\(repo.name) \(release.tagName)",
                         onImported: { [weak self] app in
                             self?.markDownloaded(asset, repoID: repoID)
                             onImported?(app)
                         },
                         onFailed: { [weak self] in self?.markFailed(asset, repoID: repoID) })
    }

    /// Records a successfully imported download. Set only after the import, so a failed or cancelled download is
    /// retried by the next automatic check. Only the newest release moves the marker, so downloading an old version
    /// doesn't hide an update.
    func markDownloaded(_ asset: GitHubAsset, repoID: UUID) {
        guard var current = repo(repoID), latest(for: current)?.asset.id == asset.id else { return }
        current.lastDownloadedURL = asset.browserDownloadUrl
        current.failedDownloadURL = nil
        update(current)
    }

    /// Records a failed or cancelled download so automatic checks don't keep fetching it. They only fetch the newest
    /// release, so an older one doesn't replace the marker.
    func markFailed(_ asset: GitHubAsset, repoID: UUID) {
        guard var current = repo(repoID), latest(for: current)?.asset.id == asset.id else { return }
        current.failedDownloadURL = asset.browserDownloadUrl
        update(current)
    }

    private func autoDownloadIfNeeded(_ id: UUID, library: LibraryStore) {
        guard let repo = repo(id), let next = nextAutoDownload(id, apps: library.apps) else { return }
        download(next.asset, from: next.release, of: repo, library: library)
    }

    /// The release an automatic check would download now.
    func nextAutoDownload(_ id: UUID, apps: [LibraryApp]) -> (release: GitHubRelease, asset: GitHubAsset)? {
        guard editingFiltersID != id, caches[id]?.latestID != nil, let repo = repo(id), let latest = latest(for: repo),
              GitHub.shouldAutoDownload(repo, latest: latest.asset.browserDownloadUrl,
                                        inLibrary: status(of: repo, apps: apps) == .upToDate) else { return nil }
        return latest
    }

    // MARK: - API

    private struct RepositoryInfo: Decodable {
        struct Owner: Decodable { var avatarUrl: URL? }
        var fullName: String
        var description: String?
        var owner: Owner?
    }

    private func fetchRepository(owner: String, name: String) async throws -> RepositoryInfo {
        let (data, _) = try await get("repos/\(owner)/\(name)", etag: nil)
        guard let data else { throw AppError("GitHub returned an empty response.") }
        return try GitHub.decoder.decode(RepositoryInfo.self, from: data)
    }

    /// Returns nil releases when GitHub says nothing changed since `etag`.
    private func fetchReleases(of repo: TrackedRepo, etag: String?) async throws -> ([GitHubRelease]?, String?) {
        let (data, response) = try await get("repos/\(repo.owner)/\(repo.name)/releases?per_page=20", etag: etag)
        let newTag = response.value(forHTTPHeaderField: "ETag")
        guard let data else { return (nil, newTag) }
        do {
            return (try GitHub.decodeReleases(data), newTag)
        } catch {
            throw AppError("Couldn't read GitHub's list of releases.")
        }
    }

    /// The release GitHub labels Latest, or nil when the repo only has pre-releases.
    private func fetchLatestRelease(of repo: TrackedRepo) async throws -> GitHubRelease? {
        let (data, _) = try await get("repos/\(repo.owner)/\(repo.name)/releases/latest", etag: nil, optional: true)
        guard let data else { return nil }
        do {
            return try GitHub.decoder.decode(GitHubRelease.self, from: data)
        } catch {
            throw AppError("Couldn't read GitHub's latest release.")
        }
    }

    /// GET against the GitHub API. Data is nil for 304 Not Modified, and for 404 Not Found when `optional`.
    private func get(_ path: String, etag: String?, optional: Bool = false) async throws -> (Data?, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: "https://api.github.com/" + path)!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Signet", forHTTPHeaderField: "User-Agent")
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        // ETags do the caching; URLCache would hide 304s and serve stale lists.
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AppError("GitHub didn't respond.") }
        switch http.statusCode {
        case 200..<300: return (data, http)
        case 304: return (nil, http)
        case 404 where optional: return (nil, http)
        case 404: throw AppError("Repo not found. Private repos aren't supported.")
        case 403, 429:
            if http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" || http.statusCode == 429 {
                let reset = http.value(forHTTPHeaderField: "X-RateLimit-Reset").flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:))
                if let reset {
                    throw AppError("GitHub's hourly limit was reached. Try again after \(reset.formatted(date: .omitted, time: .shortened)).")
                }
                throw AppError("GitHub's hourly limit was reached. Try again later.")
            }
            throw AppError("GitHub refused the request (HTTP \(http.statusCode)).")
        default:
            throw AppError("GitHub returned HTTP \(http.statusCode).")
        }
    }

    private func save() { file.save(repos) }
}

/// A newer release of a tracked repo than the copy in the library.
struct GitHubUpdate: Identifiable {
    let repo: TrackedRepo
    let release: GitHubRelease
    let asset: GitHubAsset
    /// The newest copy in the library, if it's still there.
    let local: LibraryApp?
    var id: UUID { repo.id }
    var name: String { local?.name ?? repo.displayName }
}
