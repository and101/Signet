import Foundation
import UIKit
import Zsign
import Observation

@MainActor @Observable
final class LibraryStore {
    private(set) var apps: [LibraryApp] = []
    var downloads: [Download] = []
    var lastError: String?
    /// Set when a download from a source turns out to be a different app than the source lists.
    var sourceMismatch: SourceMismatch?

    private let file = JSONFile<[LibraryApp]>("library.json")
    /// True when library.json existed but couldn't be read in full. Its folders may belong to entries this store
    /// can't see, so Clean Up leaves untracked folders alone. The original file is kept as an `.unreadable` copy.
    private(set) var indexIncomplete = false

    init() {
        apps = Self.loadApps(from: file, incomplete: &indexIncomplete)
            .filter { FileManager.default.fileExists(atPath: $0.directory.path) }
    }

    /// Decodes entries one by one, so a single bad record doesn't hide the rest of the library.
    static func loadApps(from file: JSONFile<[LibraryApp]>, incomplete: inout Bool) -> [LibraryApp] {
        guard file.exists else { return [] }
        guard let data = file.readData(),
              let entries = try? JSONDecoder().decode([Lossy<LibraryApp>].self, from: data) else {
            file.preserveUnreadable()
            incomplete = true
            return []
        }
        let apps = entries.compactMap(\.value)
        if apps.count != entries.count {
            file.preserveUnreadable()
            incomplete = true
        }
        return apps
    }

    var importedApps: [LibraryApp] { apps.filter { $0.kind == .imported }.sorted { $0.dateAdded > $1.dateAdded } }
    var signedApps: [LibraryApp] { apps.filter { $0.kind == .signed }.sorted { $0.dateAdded > $1.dateAdded } }

    func app(_ id: UUID?) -> LibraryApp? { apps.first { $0.id == id } }

    @discardableResult
    func importIPA(at url: URL, sourceURL: String? = nil, origin: SourceOrigin? = nil,
                   securityScoped: Bool = false) async throws -> LibraryApp {
        let accessing = securityScoped && url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        var app = try await Task.detached(priority: .userInitiated) {
            try AppImporter.importIPA(at: url, sourceURL: sourceURL)
        }.value
        app.sourceOrigin = origin
        try addOrRemove(app)
        Self.prehash(app)
        return app
    }

    /// Hashes a new app's files in the background so its first signing can skip them. Signing stops it early.
    static func prehash(_ app: LibraryApp) {
        let appPath = app.appURL.path, cachePath = app.digestCacheURL.path
        // Taken now, so signing or deleting before the task starts stops it too.
        let ticket = Zsign.prehashTicket()
        Task.detached(priority: .utility) {
            try? FileManager.default.createDirectory(at: Paths.digestCache, withIntermediateDirectories: true)
            Zsign.prehash(appPath: appPath, cachePath: cachePath, ticket: ticket)
        }
    }

    /// Adds an app, or, if the library list can't be saved, takes it back out and deletes its folder, so it doesn't
    /// look imported now and vanish (or get cleaned up as untracked) after a relaunch.
    func addOrRemove(_ app: LibraryApp) throws {
        guard add(app) else {
            apps.removeAll { $0.id == app.id }
            try? FileManager.default.removeItem(at: app.directory)
            throw AppError("Couldn't save the library, so \(app.name) wasn't added. Free up space and try again.")
        }
    }

    /// Adds an app and saves the index. Returns false if the index couldn't be saved.
    @discardableResult
    func add(_ app: LibraryApp) -> Bool {
        apps.append(app)
        return save()
    }

    func delete(_ id: UUID) {
        guard let app = app(id) else { return }
        Zsign.cancelPrehash() // it could save the digests again after they're deleted
        try? FileManager.default.removeItem(at: app.directory)
        try? FileManager.default.removeItem(at: app.digestCacheURL)
        apps.removeAll { $0.id == id }
        save()
    }

    // MARK: - Storage cleanup

    /// Removes library entries whose files were deleted elsewhere (e.g. in the Files app) and folders
    /// in Library that no entry refers to. Returns how many entries were removed.
    ///
    /// Signing and importing create their folder before the entry is added, so untracked folders
    /// modified within `gracePeriod` are left alone.
    @discardableResult
    func cleanUp(gracePeriod: TimeInterval = 60 * 60) async -> Int {
        let fm = FileManager.default
        let broken = apps.filter { app in
            switch app.kind {
            case .signed: !fm.fileExists(atPath: app.ipaURL.path)
            case .imported: !fm.fileExists(atPath: app.appURL.path)
            }
        }
        for app in broken { delete(app.id) }

        // Folders of entries that couldn't be decoded look untracked; never delete them. That holds on later
        // launches too, for as long as a preserved copy of the damaged index is around to recover them from.
        guard !indexIncomplete, !hasPreservedIndex else { return broken.count }
        let tracked = Set(apps.map { $0.directory.standardizedFileURL })
        let trackedIDs = Set(apps.map(\.id.uuidString))
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            let folders = (try? fm.contentsOfDirectory(at: Paths.library, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for folder in folders where !tracked.contains(folder.standardizedFileURL) && folder.isOlder(than: gracePeriod) {
                try? fm.removeItem(at: folder)
            }
            // Digests of apps that are gone (a background hash can finish after its app was deleted).
            let digests = (try? fm.contentsOfDirectory(at: Paths.digestCache, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for file in digests where !trackedIDs.contains(file.deletingPathExtension().lastPathComponent) && file.isOlder(than: gracePeriod) {
                try? fm.removeItem(at: file)
            }
        }.value
        return broken.count
    }

    // MARK: - Downloads

    @ObservationIgnored var downloadFeedback: () -> Void = {
        if UIApplication.shared.applicationState == .active {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
    }

    @MainActor @Observable
    final class Download: Identifiable {
        enum Phase { case starting, downloading, pausing, paused, importing, done }

        let id = UUID()
        let url: URL
        let name: String
        var phase = Phase.starting
        private(set) var received: Int64 = 0
        private(set) var expected: Int64 = 0
        private(set) var bytesPerSecond: Int64?
        private(set) var secondsRemaining: Int?

        var isPaused: Bool { phase == .pausing || phase == .paused }
        var canPause: Bool { phase == .starting || phase == .downloading }
        var canCancel: Bool { canPause || isPaused }
        var progress: Double? {
            guard canCancel, expected > 0 else { return nil }
            return min(1, Double(received) / Double(expected))
        }

        @ObservationIgnored private var sample: (time: TimeInterval, bytes: Int64)?
        @ObservationIgnored private var lastByteTime: TimeInterval = 0
        @ObservationIgnored var task: URLSessionDownloadTask?
        @ObservationIgnored var attempt = UUID()
        @ObservationIgnored var resumeData: Data?
        /// Called once the IPA is imported into the library. Not called if the download or import fails.
        @ObservationIgnored var onImported: ((LibraryApp) -> Void)?
        @ObservationIgnored var origin: SourceOrigin?
        /// Called if the download fails, is cancelled, or its IPA can't be imported.
        @ObservationIgnored var onFailed: (() -> Void)?

        init(url: URL, name: String) {
            self.url = url
            self.name = name
        }

        func resetRate() {
            sample = nil
            bytesPerSecond = nil
            secondsRemaining = nil
        }

        func begin(resuming: Bool) {
            attempt = UUID()
            phase = .starting
            resetRate()
            if !resuming {
                received = 0
                expected = 0
            }
        }

        func update(received: Int64, expected: Int64, now: TimeInterval = CACurrentMediaTime()) {
            guard canPause, received > 0 else { return }
            if phase == .starting { phase = .downloading }
            if sample != nil, received < self.received || now - lastByteTime >= 2.5 { resetRate() }
            guard received != self.received else { return }
            lastByteTime = now
            self.received = received
            self.expected = expected

            // Start at the first byte count of this attempt, which can include a saved partial file.
            guard let sample else {
                self.sample = (now, received)
                return
            }
            let elapsed = now - sample.time
            guard elapsed >= 1 else { return }
            self.sample = (now, received)
            let rate = Double(received - sample.bytes) / elapsed
            let smoothed = bytesPerSecond.map { Double($0) * 0.7 + rate * 0.3 } ?? rate
            bytesPerSecond = Int64(exactly: max(1, smoothed.rounded()))
            secondsRemaining = expected > received ? Int(exactly: ceil(Double(expected - received) / max(1, smoothed))) : nil
        }
    }

    /// Pass `origin` for a download from a source, so its updates can be matched to the right app and build.
    func download(from url: URL, name: String? = nil, origin: SourceOrigin? = nil,
                  onImported: ((LibraryApp) -> Void)? = nil, onFailed: (() -> Void)? = nil) {
        guard download(for: url) == nil else { return }
        let download = Download(url: url, name: name ?? url.lastPathComponent)
        download.origin = origin
        download.onImported = onImported
        download.onFailed = onFailed
        downloads.append(download)
        start(download)
    }

    private func start(_ download: Download, fresh: Bool = false) {
        // Keep the published URL for matching. Resolve it again if Allow HTTP changed during a pause.
        let url = DownloadPolicy.resolved(download.url)
        guard DownloadPolicy.allows(url) else {
            lastError = "App downloads require an HTTPS URL."
            cancel(download)
            return
        }
        let data = download.resumeData
        download.resumeData = nil
        let resuming = data != nil
        download.begin(resuming: resuming)
        let attempt = download.attempt
        let completion: @Sendable (URL?, URLResponse?, Error?) -> Void = { [weak self, weak download] location, response, error in
            // Move the file before this callback returns; URLSession deletes it afterwards.
            var saved: URL?
            if let location {
                let destination = Paths.temp.appendingPathComponent(UUID().uuidString + ".ipa")
                try? FileManager.default.moveItem(at: location, to: destination)
                saved = destination
            }
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 200
            if let failure = error as? URLError, failure.code != .cancelled {
                Self.discard(failure.userInfo[NSURLSessionDownloadTaskResumeData] as? Data)
            }
            let complete = !resuming || Self.completeResume(file: saved, response: http)
            Task { @MainActor in
                guard let self, let download else {
                    if let saved { try? FileManager.default.removeItem(at: saved) }
                    return
                }
                await self.finish(download, attempt: attempt, file: saved, status: status, error: error,
                                  resuming: resuming, complete: complete)
            }
        }
        let task: URLSessionDownloadTask
        if let data {
            task = DownloadPolicy.session.downloadTask(withResumeData: data, completionHandler: completion)
            // A resumed request can go straight to the last redirect, bypassing the redirect delegate.
            guard DownloadPolicy.allowsResume(original: task.originalRequest?.url, current: task.currentRequest?.url) else {
                task.cancel()
                start(download, fresh: true)
                return
            }
        } else {
            var request = URLRequest(url: url)
            if fresh { request.cachePolicy = .reloadIgnoringLocalCacheData }
            task = DownloadPolicy.session.downloadTask(with: request, completionHandler: completion)
        }
        download.task = task
        task.resume()

        // Sample bytes at a steady rate, even when there's no Content-Length and the fraction never changes.
        Task {
            while download.task === task, task.state == .running, download.canPause {
                download.update(received: task.countOfBytesReceived, expected: task.countOfBytesExpectedToReceive)
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    /// A 206 describes only the tail, but URLSession must deliver the entire file.
    nonisolated static func completeResume(file: URL?, response: HTTPURLResponse?) -> Bool {
        guard let file, let response else { return false }
        let size = FileManager.default.fileSize(at: file)
        if response.statusCode == 206 {
            guard let range = response.value(forHTTPHeaderField: "Content-Range"),
                  let total = range.split(separator: "/").last.flatMap({ Int64($0) }) else { return false }
            return size == total
        }
        return response.statusCode == 200 && (response.expectedContentLength < 0 || response.expectedContentLength == size)
    }

    /// Includes the brief confirmation after a successful import.
    func download(for url: URL) -> Download? {
        downloads.first { $0.url == url }
    }

    func pause(_ download: Download) {
        guard download.canPause, let task = download.task, self.download(for: download.url) === download else { return }
        download.update(received: task.countOfBytesReceived, expected: task.countOfBytesExpectedToReceive)
        download.phase = .pausing
        download.resetRate()
        download.task = nil
        let attempt = download.attempt
        task.cancel(byProducingResumeData: { data in
            Task { @MainActor in
                self.didPause(download, attempt: attempt, data: data)
            }
        })
    }

    func didPause(_ download: Download, attempt: UUID, data: Data?) {
        guard self.download(for: download.url) === download, download.attempt == attempt, download.phase == .pausing else {
            Self.discard(data)
            return
        }
        download.resumeData = data
        download.phase = .paused
    }

    func resume(_ download: Download) {
        guard download.phase == .paused, self.download(for: download.url) === download else { return }
        start(download, fresh: true)
    }

    /// Give the partial file back to URLSession for deletion without making another request.
    nonisolated private static func discard(_ data: Data?) {
        if let data { DownloadPolicy.session.downloadTask(withResumeData: data).cancel() }
    }

    /// Does nothing once the IPA is being imported, which can't be stopped.
    func cancel(_ download: Download) {
        guard download.canCancel, let index = downloads.firstIndex(where: { $0 === download }) else { return }
        downloads.remove(at: index)
        download.task?.cancel()
        download.task = nil
        Self.discard(download.resumeData)
        download.resumeData = nil
        download.onFailed?()
        download.onFailed = nil
        download.onImported = nil
    }

    func finish(_ download: Download, attempt: UUID, file: URL?, status: Int, error: Error?,
                resuming: Bool = false, complete: Bool = true) async {
        defer { if let file { try? FileManager.default.removeItem(at: file) } }
        guard download.attempt == attempt, download.canPause, self.download(for: download.url) === download else { return }
        download.task = nil

        // An expired release link or an unusable partial file gets one fresh request from the published URL.
        if resuming, error != nil || !complete || !(200..<300).contains(status) {
            start(download, fresh: true)
            return
        }
        defer {
            download.onImported = nil
            download.onFailed = nil
            if download.phase != .done { downloads.removeAll { $0 === download } }
        }
        if let error = error as? URLError, error.code == .cancelled {
            download.onFailed?()
            return
        }
        guard let file, error == nil, (200..<300).contains(status) else {
            download.onFailed?()
            if let urlError = error as? URLError, download.url.scheme?.lowercased() == "http", !DownloadPolicy.httpAllowed,
               DownloadPolicy.httpsUnavailable.contains(urlError.code) {
                lastError = "Couldn't download \(download.name) over HTTPS. To use HTTP, turn on Allow HTTP in Settings."
            } else {
                lastError = "Download of \(download.name) failed: \(error?.localizedDescription ?? "HTTP \(status)")"
            }
            return
        }
        download.resetRate()
        download.phase = .importing
        do {
            let app = try await importIPA(at: file, sourceURL: download.url.absoluteString, origin: download.origin)
            sourceMismatch = SourceMismatch(app: app, origin: download.origin, downloadURL: download.url) ?? sourceMismatch
            download.phase = .done
            downloadFeedback()
            download.onImported?(app)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1.5))
                self?.downloads.removeAll { $0 === download }
            }
        } catch {
            download.onFailed?()
            lastError = "Couldn't import \(download.name): \(error.localizedDescription)"
        }
    }

    /// A `library.unreadable-*.json` copy left by an earlier launch.
    var hasPreservedIndex: Bool {
        let folder = file.url.deletingLastPathComponent()
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return items.contains { $0.hasPrefix("library.unreadable-") }
    }

    /// Deletes saved copies of a damaged index, letting Clean Up remove untracked folders again.
    func removePreservedIndex() {
        let folder = file.url.deletingLastPathComponent()
        let items = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        for name in items where name.hasPrefix("library.unreadable-") {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
        indexIncomplete = false
    }

    @discardableResult
    private func save() -> Bool { file.save(apps) }
}
