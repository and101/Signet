import Foundation
import ZIPFoundation

/// Limits are deliberately generous for large games and backups; tweak tar data is held in memory.
struct ArchiveBudget {
    var remaining: UInt64
    let perEntry: UInt64
    let entries: Int
    static let ipa = ArchiveBudget(remaining: 16 * 1024 * 1024 * 1024, perEntry: 8 * 1024 * 1024 * 1024, entries: 200_000)
    static let backup = ArchiveBudget(remaining: 32 * 1024 * 1024 * 1024, perEntry: 8 * 1024 * 1024 * 1024, entries: 400_000)
    static let manifestLimit: UInt64 = 16 * 1024 * 1024

    mutating func consume(_ count: UInt64) throws {
        guard count <= remaining else { throw AppError("The archive exceeds the extraction size limit.") }
        remaining -= count
    }

    /// Returns the total declared size, for the free-space check.
    @discardableResult
    func validate(_ archive: Archive, body: (Entry) -> Void = { _ in }) throws -> UInt64 {
        var budget = self
        var count = 0
        for entry in archive {
            count += 1
            if entry.type == .symlink { try Self.checkSymlinkSize(entry) }
            // Folders hold no data. Some ZIP64 writers leave their size as 0xFFFFFFFF, so it isn't counted.
            let size = entry.type == .directory ? 0 : entry.uncompressedSize
            guard count <= entries, size <= perEntry else {
                throw AppError("The archive has too many files or an oversized entry.")
            }
            try budget.consume(size)
            body(entry)
        }
        // ZIPFoundation's iterator also ends when it can't read an entry, so a damaged archive would look complete.
        guard archive.declaredEntryCount == UInt64(count) else { throw AppError("The archive is damaged.") }
        return remaining - budget.remaining
    }


    /// Fails before extracting rather than filling the disk partway through. Skipped if capacity can't be read.
    static func checkFreeSpace(needed: UInt64, at folder: URL) throws {
        let available = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        try checkFreeSpace(needed: needed, available: available)
    }

    static func checkFreeSpace(needed: UInt64, available: Int64?) throws {
        // Some volumes report 0 when the figure isn't available; a really full disk fails while writing anyway.
        guard let available, available > 0 else { return }
        // The extracted size plus 10% headroom.
        let required = needed.addingReportingOverflow(needed / 10)
        guard !required.overflow, UInt64(available) >= required.partialValue else {
            let format = ByteCountFormatter()
            throw AppError("Not enough free space. Needs about \(format.string(fromByteCount: Int64(clamping: required.partialValue))), \(format.string(fromByteCount: available)) free.")
        }
    }

    /// Files are streamed with an actual-byte budget, even if ZIP size metadata is dishonest.
    mutating func extract(_ entry: Entry, from archive: Archive, to url: URL, root: URL) throws {
        if entry.type == .symlink { try Self.checkSymlinkSize(entry) }
        let fm = FileManager.default
        try Self.checkContained(url, in: root)
        if entry.type == .directory {
            // Created here rather than by ZIPFoundation, which would apply the archived mode at once: a read-only
            // folder (0555) would then refuse the files that follow it. Folder modes don't matter to an app.
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return
        }
        if entry.type != .file {
            // Preserve ZIPFoundation's symlink containment and file attribute handling.
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try consume(entry.uncompressedSize)
            let checksum = try archive.extract(entry, to: url)
            guard checksum == entry.checksum else { throw AppError("The archive is damaged.") }
            return
        }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // attributesOfItem doesn't follow links, so an extracted link can't be written through.
        guard (try? fm.attributesOfItem(atPath: url.path)) == nil, fm.createFile(atPath: url.path, contents: nil) else {
            throw AppError("The archive contains a duplicate or unwritable file.")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var written: UInt64 = 0
        let checksum = try archive.extract(entry, bufferSize: Self.extractChunkSize) { data in
            // The declared size is what the free-space check reserved, so a dishonest entry can't write past it.
            guard UInt64(data.count) <= entry.uncompressedSize - written else { throw AppError("The archive is damaged.") }
            guard UInt64(data.count) <= perEntry - written else { throw AppError("An archive entry exceeds the extraction size limit.") }
            try consume(UInt64(data.count))
            written += UInt64(data.count)
            try handle.write(contentsOf: data)
        }
        guard checksum == entry.checksum, written == entry.uncompressedSize else { throw AppError("The archive is damaged.") }
        try fm.setAttributes(entry.fileAttributes, ofItemAtPath: url.path)
    }

    static func unzip(_ source: URL, to destination: URL, limits: ArchiveBudget = .ipa,
                      retainedLimit: Int = retainedHeaderLimit) throws {
        let archive = try Archive(url: source, accessMode: .read)
        var entries: [Entry] = []
        var headerData = 0
        let needed = try limits.validate(archive) { entry in
            headerData += entry.headerDataCount
            if headerData <= retainedLimit { entries.append(entry) } else { entries = [] }
        }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try checkFreeSpace(needed: needed, at: destination)
        if headerData <= retainedLimit,
           try limits.extractInParallel(entries, from: source, links: archive, to: destination, folderLimit: retainedLimit) { return }
        entries = []
        var budget = limits
        for entry in archive {
            try budget.extract(entry, from: archive, to: destination.appendingPathComponent(entry.path), root: destination)
        }
    }

    /// Most header data kept in memory to extract on several threads; an app with 25,000 files has a few megabytes.
    /// Many entries can share one oversized header, so a small archive could otherwise take gigabytes. Past this,
    /// entries are read and extracted one at a time. The list of folders to create has the same limit, because a deep
    /// path adds every folder above it.
    static let retainedHeaderLimit = 64 * 1024 * 1024

    // MARK: - Extracting on several threads

    /// Extracts entries `validate` has accepted: folders first, then files on several threads, then links. No link
    /// from the archive exists while files are written, so none can be written through. Returns false, having written
    /// nothing, if the archive has a file under one of its own links, which depends on the order of the entries, or if
    /// listing its folders would take more than `folderLimit` bytes.
    private func extractInParallel(_ entries: [Entry], from source: URL, links archive: Archive, to destination: URL,
                                   folderLimit: Int) throws -> Bool {
        var folders = Set<String>()
        var folderBytes = 0
        var files: [(path: String, index: Int)] = [] // indexes of `entries`
        var links: [(path: String, index: Int)] = []
        for (index, entry) in entries.enumerated() {
            guard let path = try Self.relativePath(of: entry) else { continue }
            var folder = path[...]
            if entry.type != .directory {
                if entry.type == .file { files.append((path, index)) } else { links.append((path, index)) }
                guard let slash = path.utf8.lastIndex(of: Self.slash) else { continue }
                folder = path[..<slash]
            }
            // The folder and the folders it's in.
            while folders.insert(String(folder)).inserted {
                folderBytes += folder.utf8.count + 64 // and about what the set needs for each
                guard folderBytes <= folderLimit else { return false }
                guard let slash = folder.utf8.lastIndex(of: Self.slash) else { break }
                folder = folder[..<slash]
            }
        }
        guard !links.contains(where: { folders.contains($0.path) }) else { return false }

        let base = destination.path
        for folder in folders.sorted() { // parents sort before what's in them
            let path = base + "/" + folder
            var status = stat()
            // Something already there must be a real folder, not a link to one.
            guard mkdir(path, 0o755) == 0 || (errno == EEXIST && lstat(path, &status) == 0 && status.st_mode & S_IFMT == S_IFDIR) else {
                throw AppError("The archive contains a duplicate or unwritable file.")
            }
        }

        files.sort { entries[$0.index].uncompressedSize > entries[$1.index].uncompressedSize } // so no thread is left with a big one at the end
        let queue = ExtractionQueue(count: files.count)
        DispatchQueue.concurrentPerform(iterations: min(files.count, ProcessInfo.processInfo.activeProcessorCount)) { _ in
            do {
                // ZIPFoundation reads through one file position, so each thread opens the archive for itself.
                let archive = try Archive(url: source, accessMode: .read)
                while let index = queue.next() {
                    try autoreleasepool { try write(entries[files[index].index], from: archive, to: base + "/" + files[index].path) }
                }
            } catch {
                queue.stop(error)
            }
        }
        if let error = queue.error { throw error }

        var budget = self
        for link in links {
            try budget.extract(entries[link.index], from: archive, to: destination.appendingPathComponent(link.path), root: destination)
        }
        return true
    }

    /// Writes one file, and never over something that's already there. Its folder has been created and is a real one.
    private func write(_ entry: Entry, from archive: Archive, to path: String) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { throw AppError("The archive contains a duplicate or unwritable file.") }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }
        let size = entry.uncompressedSize
        var written: UInt64 = 0
        let checksum = try archive.extract(entry, bufferSize: Self.extractChunkSize) { data in
            // The declared size is what `validate` counted, so a dishonest entry can't write past it.
            guard UInt64(data.count) <= size - written else { throw AppError("The archive is damaged.") }
            try data.withUnsafeBytes { bytes in
                var done = 0
                while done < bytes.count {
                    let count = Darwin.write(fd, bytes.baseAddress! + done, bytes.count - done)
                    if count < 0, errno == EINTR { continue }
                    guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    done += count
                }
            }
            written += UInt64(data.count)
        }
        guard checksum == entry.checksum, written == size else { throw AppError("The archive is damaged.") }
        let attributes = entry.fileAttributes
        if let modified = attributes[.modificationDate] as? Date {
            let seconds = timeval(tv_sec: Int(modified.timeIntervalSince1970), tv_usec: 0)
            guard futimes(fd, [seconds, seconds]) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        if let permissions = attributes[.posixPermissions] as? NSNumber {
            guard fchmod(fd, mode_t(permissions.uint16Value)) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    /// An entry's path without empty or "." parts, or nil for the archive's top folder itself.
    private static func relativePath(of entry: Entry) throws -> String? {
        let path = entry.path
        guard path.utf8.count < PATH_MAX else { throw AppError("The archive contains a path that's too long.") }
        let parts = components(of: path).filter { $0 != "." }
        // A zero byte would end the path early for the system calls that take it.
        guard !parts.contains(".."), !path.utf8.contains(0) else { throw AppError("The archive contains an unsafe path.") }
        if parts.isEmpty {
            guard entry.type == .directory, !path.isEmpty, !path.hasPrefix("/") else { throw AppError("The archive contains an unsafe path.") }
            return nil
        }
        return parts.joined(separator: "/")
    }

    private static let slash = UInt8(ascii: "/")

    /// The names in a path, split byte by byte as the file system does. Splitting a String by "/" goes by whole
    /// characters, so it misses a slash with a combining accent after it, and with it a "..".
    private static func components(of path: String) -> [Substring] {
        path.utf8.split(separator: slash).map(Substring.init)
    }

    /// Whether a path is below a folder, also compared byte by byte.
    private static func isPath(_ path: String, below folder: String) -> Bool {
        path.utf8.starts(with: (folder + "/").utf8)
    }

    /// Hands out files to the extracting threads until one of them fails.
    private final class ExtractionQueue: @unchecked Sendable {
        private let lock = NSLock()
        private let count: Int
        private var position = 0
        private var failure: Error?
        init(count: Int) { self.count = count }
        var error: Error? { lock.withLock { failure } }
        func next() -> Int? {
            lock.withLock {
                guard failure == nil, position < count else { return nil }
                defer { position += 1 }
                return position
            }
        }
        func stop(_ error: Error) { lock.withLock { failure = failure ?? error } }
    }

    /// Read and write files in 256 KiB pieces; ZIPFoundation's 16 KiB default spends much of its time per chunk.
    static let extractChunkSize = 256 * 1024

    /// Longest symlink target accepted; real bundle links (Versions/Current and the like) are far shorter.
    static let symlinkLimit: UInt64 = 4096

    /// ZIPFoundation reads a symlink's target using the size in its local header, which the central directory
    /// (and so `Entry.compressedSize`) doesn't vouch for. Bound both before anything is read.
    /// (`localHeaderCompressedSize` is a Signet patch to the vendored ZIPFoundation.)
    static func checkSymlinkSize(_ entry: Entry) throws {
        let tooLarge = AppError("The archive contains an oversized symbolic link.")
        guard entry.compressedSize <= symlinkLimit, entry.uncompressedSize <= symlinkLimit else { throw tooLarge }
        let size = entry.localHeaderCompressedSize
        guard size <= symlinkLimit else { throw tooLarge }
        // ZIPFoundation reads exactly the local size, so it must match the declared size the budget charges.
        guard size == entry.uncompressedSize else { throw AppError("The archive is damaged.") }
    }

    /// Checks `url` stays inside `root`: its components below `root` may not step up or sideways, and after
    /// following links already extracted, its nearest existing folder must still be inside `root`.
    /// Nothing is standardised: Foundation drops /private only from paths that exist, so on device a missing file
    /// under /private/var would never match its existing root. Only existing paths are resolved, on both sides.
    static func checkContained(_ url: URL, in root: URL) throws {
        let unsafe = AppError("The archive contains an unsafe path.")
        let base = root.path
        guard isPath(url.path, below: base) else { throw unsafe }
        let parts = components(of: url.path).dropFirst(components(of: base).count)
        guard !parts.isEmpty, !parts.contains("..") else { throw unsafe }
        let fm = FileManager.default
        let resolvedBase = root.resolvingSymlinksInPath().path
        // Nearest existing ancestor; attributesOfItem doesn't follow links, so a dangling link counts as existing.
        var ancestor = url.deletingLastPathComponent()
        while ancestor.path.utf8.count > base.utf8.count, (try? fm.attributesOfItem(atPath: ancestor.path)) == nil {
            ancestor = ancestor.deletingLastPathComponent()
        }
        let resolved = ancestor.resolvingSymlinksInPath().path
        guard resolved == resolvedBase || isPath(resolved, below: resolvedBase) else { throw unsafe }
    }
}
