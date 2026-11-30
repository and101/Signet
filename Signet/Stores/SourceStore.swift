import Foundation
import Observation

@MainActor @Observable
final class SourceStore {
    private(set) var sources: [SavedSource] = []
    private(set) var repositories: [UUID: SourceRepository] = [:]
    private(set) var errors: [UUID: String] = [:]
    private(set) var loading: Set<UUID> = []
    /// Goes up whenever a source's apps change, so views can redo their lists only then.
    private(set) var revision = 0
    private var lastRefresh: Date?
    /// ETags of the copies in `repositories`, to skip downloading sources that haven't changed.
    private var etags: [UUID: String] = [:]
    private var savedCopies: Task<Void, Never>?
    private var refreshing: [UUID: Task<Void, Never>] = [:]

    /// Sources are checked for updates when Signet opens, at most this often.
    static let automaticRefreshInterval: TimeInterval = 15 * 60

    private let file = JSONFile<[SavedSource]>("sources.json")

    /// Signet's own source, added once on first launch so Signet's updates show up like any other app's.
    static let signetSourceURL = URL(string: "https://and101.github.io/Signet/source.json")!
    private static let seededKey = "addedSignetSource"

    init() {
        sources = file.load() ?? []
        addSignetSourceOnce()
    }

    /// Adds Signet's source the first time Signet runs (or after an update from a version without it). If the user
    /// deletes it, it stays deleted.
    private func addSignetSourceOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: Self.seededKey) else { return }
        defaults.set(true, forKey: Self.seededKey)
        guard !sources.contains(where: { $0.url == Self.signetSourceURL }) else { return }
        sources.insert(SavedSource(url: Self.signetSourceURL, name: "Signet",
                                   iconURL: URL(string: "https://and101.github.io/Signet/icon.png")), at: 0)
        save()
    }

    func add(_ urlString: String) async throws {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        // Saved as typed; fetch resolves it, so an http source works again if Allow HTTP is turned on later.
        guard let url = URL(string: trimmed), DownloadPolicy.allows(DownloadPolicy.resolved(url)) else {
            throw AppError(DownloadPolicy.httpAllowed ? "Enter a valid web URL." : "Enter a valid HTTPS URL.")
        }
        guard !sources.contains(where: { DownloadPolicy.upgraded($0.url) == DownloadPolicy.upgraded(url) }) else {
            throw AppError("That source is already added.")
        }
        guard let fetched = try await Self.fetch(url, etag: nil) else { throw AppError("Not a valid AltStore-style source.") }
        let repo = fetched.repository
        // Another add may have finished while this one was fetching.
        guard !sources.contains(where: { DownloadPolicy.upgraded($0.url) == DownloadPolicy.upgraded(url) }) else {
            throw AppError("That source is already added.")
        }
        let source = SavedSource(url: url, name: repo.name ?? url.host ?? "Source", iconURL: repo.iconURL)
        sources.append(source)
        setRepository(repo, etag: fetched.etag, for: source.id)
        let id = source.id
        Task.detached(priority: .utility) { Self.saveCopy(fetched, for: id) }
        save()
    }

    /// Adds sources restored from a backup, skipping URLs that are already added. Returns how many were added.
    @discardableResult
    func restore(_ restored: [SavedSource]) -> Int {
        // Compared as https, and against what this restore has already accepted, so a backup holding both the http
        // and https spelling of a source adds it once.
        var urls = Set(sources.map { DownloadPolicy.upgraded($0.url) })
        var ids = Set(sources.map(\.id))
        let new = restored.filter { source in
            let url = DownloadPolicy.upgraded(source.url)
            // Check both before reserving either, so a rejected record doesn't block a later valid one.
            guard !urls.contains(url), !ids.contains(source.id) else { return false }
            urls.insert(url)
            ids.insert(source.id)
            return true
        }
        guard !new.isEmpty else { return 0 }
        sources.append(contentsOf: new)
        save()
        return new.count
    }

    func delete(_ id: UUID) {
        sources.removeAll { $0.id == id }
        setRepository(nil, etag: nil, for: id)
        save()
        Task.detached(priority: .utility) { Self.removeCopy(for: id) }
    }

    /// Refreshes one source. A refresh already running for it is joined, not repeated, so an older response can never
    /// land after a newer one, in memory or on disk.
    func refresh(_ source: SavedSource) async {
        if let running = refreshing[source.id] { return await running.value }
        let task = Task { await performRefresh(source) }
        refreshing[source.id] = task
        await task.value
        refreshing[source.id] = nil
    }

    private func performRefresh(_ source: SavedSource) async {
        loading.insert(source.id)
        defer { loading.remove(source.id) }
        do {
            // Only ask "changed since?" about a copy that's actually showing.
            let etag = repositories[source.id] == nil ? nil : etags[source.id]
            if let fetched = try await Self.fetch(source.url, etag: etag), sources.contains(where: { $0.id == source.id }) {
                setRepository(fetched.repository, etag: fetched.etag, for: source.id)
                let id = source.id
                // Finished before the refresh is, so the next refresh's copy is always written after this one.
                await Task.detached(priority: .utility) { Self.saveCopy(fetched, for: id) }.value
            }
            errors[source.id] = nil
        } catch {
            errors[source.id] = error.localizedDescription
        }
    }

    /// Refreshes every source unless that was done within `automaticRefreshInterval`.
    func refreshIfStale() async {
        await loadSavedCopies()
        if let lastRefresh, Date().timeIntervalSince(lastRefresh) < Self.automaticRefreshInterval { return }
        await refreshAll()
    }

    func refreshAll() async {
        await loadSavedCopies()
        lastRefresh = Date()
        await withTaskGroup(of: Void.self) { group in
            for source in sources {
                group.addTask { await self.refresh(source) }
            }
        }
    }

    var allApps: [(source: SavedSource, app: SourceApp)] {
        sources.flatMap { source in
            (repositories[source.id]?.apps ?? []).map { (source, $0) }
        }
    }

    /// Newer versions of library apps offered by these sources, sorted by name. Apps tracked through a
    /// GitHub repo are left out; the repo reports their updates.
    func updates(for library: LibraryStore, github: GitHubStore) -> [SourceUpdate] {
        let tracked = Set(library.apps.filter { github.repo(for: $0) != nil }.map(SourceUpdates.key(for:)))
        let offers = allApps.map { SourceOffer(sourceName: $0.source.name, sourceID: $0.source.id, app: $0.app) }
        return SourceUpdates.find(library: library.apps, offers: offers, excluded: tracked).values
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func setRepository(_ repository: SourceRepository?, etag: String?, for id: UUID) {
        repositories[id] = repository
        etags[id] = etag
        revision += 1
    }

    /// Shows the copies saved by the last fetch, once per launch, so sources appear before the network answers.
    func loadSavedCopies() async {
        if savedCopies == nil {
            let ids = sources.map(\.id)
            savedCopies = Task {
                let copies = await Task.detached(priority: .userInitiated) { Self.readCopies(keeping: ids) }.value
                for (id, copy) in copies where repositories[id] == nil && sources.contains(where: { $0.id == id }) {
                    setRepository(copy.repository, etag: copy.etag, for: id)
                }
            }
        }
        await savedCopies?.value
    }

    // MARK: - Fetching and saved copies

    struct Fetched {
        let repository: SourceRepository
        let data: Data
        let etag: String?
    }

    /// Fetches and decodes a source off the main actor. Returns nil when the server says nothing changed since `etag`.
    nonisolated private static func fetch(_ saved: URL, etag: String?) async throws -> Fetched? {
        let url = DownloadPolicy.resolved(saved)
        guard DownloadPolicy.allows(url) else { throw AppError("Sources require an HTTPS URL.") }
        var request = URLRequest(url: url)
        if let etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        // ETags do the caching; URLCache would hide 304s.
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data
        let response: URLResponse
        do {
            // Read with a limit: a misconfigured source serving something huge would otherwise fill memory.
            (data, response) = try await DownloadPolicy.data(for: request, limit: Self.responseLimit)
        } catch is DownloadPolicy.TooLarge {
            throw AppError("This source is too large.")
        } catch let error as URLError where url != saved && DownloadPolicy.httpsUnavailable.contains(error.code) {
            // Only failures that suggest the server has no working HTTPS; offline and the like pass through.
            throw AppError("Couldn't reach this source over HTTPS. To use HTTP, turn on Allow HTTP in Settings.")
        }
        let http = response as? HTTPURLResponse
        if etag != nil, http?.statusCode == 304 { return nil }
        if let http, !(200..<300).contains(http.statusCode) {
            throw AppError("HTTP \(http.statusCode)")
        }
        do {
            let repository = try JSONDecoder().decode(SourceRepository.self, from: data)
            return Fetched(repository: repository, data: data, etag: http?.value(forHTTPHeaderField: "ETag"))
        } catch {
            throw AppError("Not a valid AltStore-style source.")
        }
    }

    /// One file per source: the ETag on the first line (empty without one), then the body exactly as fetched. One
    /// atomic write keeps the two together, so a slower save can never pair a body with another response's ETag.
    nonisolated private static func copyURL(for id: UUID) -> URL {
        Paths.sourceCache.appendingPathComponent(id.uuidString + ".source")
    }

    nonisolated private static func saveCopy(_ fetched: Fetched, for id: UUID) {
        try? FileManager.default.createDirectory(at: Paths.sourceCache, withIntermediateDirectories: true)
        // Header values can't contain line breaks, but don't trust the server on it.
        let etag = (fetched.etag ?? "").filter { !$0.isNewline }
        var record = Data((etag + "\n").utf8)
        record.append(fetched.data)
        try? record.write(to: copyURL(for: id), options: .atomic)
    }

    nonisolated private static func removeCopy(for id: UUID) {
        try? FileManager.default.removeItem(at: copyURL(for: id))
    }

    /// Decodes the saved copies of these sources and deletes everything else in the folder (copies of deleted sources,
    /// unreadable ones, older formats).
    nonisolated private static func readCopies(keeping ids: [UUID]) -> [UUID: (repository: SourceRepository, etag: String?)] {
        let fm = FileManager.default
        let wanted = Set(ids.map { copyURL(for: $0).lastPathComponent })
        for file in (try? fm.contentsOfDirectory(atPath: Paths.sourceCache.path)) ?? [] where !wanted.contains(file) {
            try? fm.removeItem(at: Paths.sourceCache.appendingPathComponent(file))
        }
        var copies: [UUID: (repository: SourceRepository, etag: String?)] = [:]
        for id in ids {
            guard let record = try? Data(contentsOf: copyURL(for: id)) else { continue }
            guard let newline = record.firstIndex(of: UInt8(ascii: "\n")),
                  let repository = try? JSONDecoder().decode(SourceRepository.self, from: record[(newline + 1)...]) else {
                removeCopy(for: id)
                continue
            }
            let etag = String(decoding: record[..<newline], as: UTF8.self)
            copies[id] = (repository, etag.isEmpty ? nil : etag)
        }
        return copies
    }

    /// Far above any real source (large ones are a few megabytes of JSON).
    nonisolated static let responseLimit = 32 * 1024 * 1024


    private func save() { file.save(sources) }
}
