import Foundation
import zlib

/// Writes a folder to a ZIP archive in one pass, using every core.
///
/// ZIPFoundation's `zipItem` re-reads and rewrites the archive's whole file list for each file it adds, so an app with
/// tens of thousands of files spent most of its signing time there. Here the list is kept in memory and written once.
/// Files are read (and deflated) on several threads a round at a time, and each round is written in order.
enum IPAWriter {
    /// Zips `folder`, keeping its own name as the archive's top level. Never replaces an existing file, and leaves
    /// nothing behind when it fails.
    static func zip(_ folder: URL, to destination: URL, compress: Bool) throws {
        var entries = try collectEntries(in: folder)
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw posixError(destination.path) }
        do {
            try write(&entries, root: folder.deletingLastPathComponent().path, compress: compress, to: fd)
        } catch {
            close(fd)
            unlink(destination.path)
            throw error
        }
        guard close(fd) == 0 else {
            let error = posixError(destination.path)
            unlink(destination.path)
            throw error
        }
    }

    // MARK: - Entries

    private struct Entry {
        /// Relative to the folder's parent, as stored in the archive; folders end in a slash.
        let name: [CChar]
        let size: UInt64
        let mode: mode_t
        let date: UInt16
        let time: UInt16
        var offset: UInt64 = 0
        var crc: UInt32 = 0
        var compressedSize: UInt64 = 0
        var deflated = false

        var nameLength: Int { name.count - 1 } // without the terminating zero
        var isFile: Bool { mode & S_IFMT == S_IFREG }
        var isLink: Bool { mode & S_IFMT == S_IFLNK }
        /// Decided from the original size alone, with room for deflate to grow it, because the header is laid out first.
        var isZIP64: Bool { size >= 0xFF00_0000 }
    }

    private static func collectEntries(in folder: URL) throws -> [Entry] {
        let root = folder.path
        // Paths in the archive start with the folder's own name.
        let prefix = folder.deletingLastPathComponent().path.utf8.count + 1
        var argument: [UnsafeMutablePointer<CChar>?] = [strdup(root), nil]
        defer { free(argument[0]) }
        guard let walker = fts_open(&argument, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw posixError(root) }
        defer { fts_close(walker) }
        var entries: [Entry] = []
        errno = 0
        while let item = fts_read(walker) {
            let info = Int32(item.pointee.fts_info)
            if info == FTS_DP { continue }
            guard info != FTS_DNR, info != FTS_ERR, info != FTS_NS, info != FTS_DC, let status = item.pointee.fts_statp else {
                errno = item.pointee.fts_errno
                throw posixError(String(cString: item.pointee.fts_path))
            }
            let kind = status.pointee.st_mode & S_IFMT
            guard kind == S_IFREG || kind == S_IFDIR || kind == S_IFLNK else {
                throw AppError("\(String(cString: item.pointee.fts_path)) isn't a file, folder or link.")
            }
            let length = Int(item.pointee.fts_pathlen)
            var name = [CChar](UnsafeBufferPointer(start: item.pointee.fts_path + prefix, count: length - prefix))
            if kind == S_IFDIR { name.append(CChar(UInt8(ascii: "/"))) }
            name.append(0)
            guard name.count - 1 <= Int(UInt16.max) else { throw AppError("A file's path is too long to package.") }
            let (date, time) = dosDate(status.pointee.st_mtimespec.tv_sec)
            entries.append(Entry(name: name, size: kind == S_IFDIR ? 0 : UInt64(status.pointee.st_size),
                                 mode: status.pointee.st_mode, date: date, time: time))
            errno = 0
        }
        guard errno == 0 else { throw posixError(root) }
        return entries
    }

    /// MS-DOS date and time in UTC, kept to 1980 to 2099 as ZIPFoundation does. Worked out here because gmtime checks for a
    /// time zone change on every call, which adds up over thousands of files.
    static func dosDate(_ seconds: Int) -> (date: UInt16, time: UInt16) {
        let earliest = 315_532_800, latest = 4_102_444_799 // 1980-01-01 00:00:00 and 2099-12-31 23:59:59
        let seconds = min(max(seconds, earliest), latest)
        let secondOfDay = seconds % 86_400
        // Days since 1 March 1960, whose years (from March) are all four-year cycles until 2100.
        let days = seconds / 86_400 + 3_593
        let cycle = days / 1_461, dayOfCycle = days % 1_461
        let yearOfCycle = min(dayOfCycle / 365, 3)
        let dayOfYear = dayOfCycle - yearOfCycle * 365
        let month = (5 * dayOfYear + 2) / 153 // from March
        let day = dayOfYear - (153 * month + 2) / 5 + 1
        let year = 1960 + cycle * 4 + yearOfCycle + (month >= 10 ? 1 : 0)
        return (UInt16(day + (month >= 10 ? month - 9 : month + 3) * 32 + (year - 1980) * 512),
                UInt16(secondOfDay % 60 / 2 + secondOfDay / 60 % 60 * 32 + secondOfDay / 3_600 * 2048))
    }

    // MARK: - Writing

    /// Files this size and up are split into pieces; smaller ones are grouped until they add up to it.
    private static let pieceSize = 1 << 20
    private static let groupLimit = 256

    /// What one thread prepares: either some whole entries with their headers, or a piece of one large file.
    private enum Work {
        case group(Range<Int>)
        case piece(entry: Int, offset: UInt64, length: Int, isLast: Bool)
    }

    /// A thread's buffers, reused between rounds, and what it produced.
    private struct Slot {
        var input = Buffer()
        var output = Buffer()
        var crc: UInt32 = 0
        var error: Error?
    }

    private struct Buffer {
        private(set) var base = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        private(set) var capacity = 1
        var count = 0

        mutating func reserve(_ needed: Int) {
            guard needed > capacity else { return }
            let size = max(needed, capacity * 2)
            let grown = UnsafeMutablePointer<UInt8>.allocate(capacity: size)
            grown.update(from: base, count: count)
            base.deallocate()
            base = grown
            capacity = size
        }

        mutating func append(_ value: UInt16) { append(bytesOf: value.littleEndian) }
        mutating func append(_ value: UInt32) { append(bytesOf: value.littleEndian) }
        mutating func append(_ value: UInt64) { append(bytesOf: value.littleEndian) }

        private mutating func append<T>(bytesOf value: T) {
            withUnsafeBytes(of: value) { append($0) }
        }

        mutating func append(_ bytes: UnsafeRawBufferPointer) {
            guard let source = bytes.baseAddress else { return }
            reserve(count + bytes.count)
            memcpy(base + count, source, bytes.count)
            count += bytes.count
        }

        func deallocate() { base.deallocate() }
    }

    private static func write(_ entries: inout [Entry], root: String, compress: Bool, to fd: Int32) throws {
        let work = plan(entries)
        let width = max(2, ProcessInfo.processInfo.activeProcessorCount) * 2
        let slots = UnsafeMutableBufferPointer<Slot>.allocate(capacity: width)
        for index in slots.indices { slots.initializeElement(at: index, to: Slot()) } // each with buffers of its own
        defer {
            for slot in slots { slot.input.deallocate(); slot.output.deallocate() }
            slots.deinitialize()
            slots.deallocate()
        }

        var position: UInt64 = 0
        try entries.withUnsafeMutableBufferPointer { entries in
            // Every piece of work changes only its own slot and its own entries.
            nonisolated(unsafe) let entries = entries
            nonisolated(unsafe) let slots = slots
            for start in stride(from: 0, to: work.count, by: width) {
                let round = start..<min(start + width, work.count)
                DispatchQueue.concurrentPerform(iterations: round.count) { index in
                    slots[index].output.count = 0
                    slots[index].error = nil
                    do {
                        switch work[start + index] {
                        case .group(let range):
                            for entry in range { try add(&entries[entry], root: root, compress: compress, slot: &slots[index]) }
                        case .piece(let entry, let offset, let length, let isLast):
                            try readPiece(of: entries[entry], root: root, at: offset, length: length, isLast: isLast,
                                          compress: compress, slot: &slots[index])
                        }
                    } catch {
                        slots[index].error = error
                    }
                }
                for index in 0..<round.count {
                    if let error = slots[index].error { throw error }
                    let output = slots[index].output
                    switch work[start + index] {
                    case .group(let range):
                        // Offsets were counted from the start of the group.
                        for entry in range { entries[entry].offset += position }
                    case .piece(let entry, let offset, let length, let isLast):
                        if offset == 0 {
                            // Its size and checksum aren't known yet, so the header is written over once they are.
                            entries[entry].offset = position
                            entries[entry].deflated = compress
                            var header = Buffer()
                            defer { header.deallocate() }
                            appendLocalHeader(entries[entry], to: &header)
                            try writeAll(fd, header.base, header.count)
                            position += UInt64(header.count)
                        }
                        entries[entry].crc = offset == 0 ? slots[index].crc
                            : UInt32(truncatingIfNeeded: crc32_combine(uLong(entries[entry].crc), uLong(slots[index].crc), length))
                        entries[entry].compressedSize += UInt64(output.count)
                        if isLast {
                            var header = Buffer()
                            defer { header.deallocate() }
                            appendLocalHeader(entries[entry], to: &header)
                            guard pwrite(fd, header.base, header.count, off_t(entries[entry].offset)) == header.count else {
                                throw posixError("the IPA")
                            }
                        }
                    }
                    try writeAll(fd, output.base, output.count)
                    position += UInt64(output.count)
                }
            }
        }

        var directory = Buffer()
        defer { directory.deallocate() }
        for entry in entries { appendCentralHeader(entry, to: &directory) }
        appendEnd(entryCount: entries.count, size: UInt64(directory.count), offset: position, to: &directory)
        try writeAll(fd, directory.base, directory.count)
    }

    private static func plan(_ entries: [Entry]) -> [Work] {
        var work: [Work] = []
        var first = 0
        var total: UInt64 = 0
        func closeGroup(at end: Int) {
            if first < end { work.append(.group(first..<end)) }
            first = end
            total = 0
        }
        for (index, entry) in entries.enumerated() {
            if entry.isFile, entry.size >= UInt64(pieceSize) {
                closeGroup(at: index)
                first = index + 1
                for offset in stride(from: 0, to: entry.size, by: pieceSize) {
                    let length = min(UInt64(pieceSize), entry.size - offset)
                    work.append(.piece(entry: index, offset: offset, length: Int(length), isLast: offset + length == entry.size))
                }
            } else {
                if total + entry.size > UInt64(pieceSize) || index - first >= groupLimit { closeGroup(at: index) }
                total += entry.size
            }
        }
        closeGroup(at: entries.count)
        return work
    }

    /// Adds a whole small entry, header and all, to the slot's output.
    private static func add(_ entry: inout Entry, root: String, compress: Bool, slot: inout Slot) throws {
        let size = Int(entry.size)
        slot.input.count = 0
        slot.input.reserve(size + 1)
        if entry.isFile {
            try read(entry, root: root, at: 0, length: size, isLast: true, into: &slot.input)
        } else if entry.isLink {
            // One byte more than expected shows a target that grew.
            let length = withPath(of: entry, root: root) { readlink($0, slot.input.base, size + 1) }
            guard length == size else { throw changed(entry) }
            slot.input.count = size
        }
        entry.offset = UInt64(slot.output.count)
        entry.crc = checksum(slot.input)
        entry.compressedSize = entry.size
        let headerStart = slot.output.count
        appendLocalHeader(entry, to: &slot.output)
        let dataStart = slot.output.count
        if compress, entry.isFile, size > 0 {
            try deflatePiece(slot.input, isLast: true, into: &slot.output)
            let compressed = slot.output.count - dataStart
            if compressed < size {
                entry.deflated = true
                entry.compressedSize = UInt64(compressed)
                // Same length as before, now with the method and size.
                slot.output.count = headerStart
                appendLocalHeader(entry, to: &slot.output)
                slot.output.count = dataStart + compressed
                return
            }
            slot.output.count = dataStart // didn't get smaller: store it
        }
        slot.output.append(UnsafeRawBufferPointer(start: slot.input.base, count: size))
    }

    private static func readPiece(of entry: Entry, root: String, at offset: UInt64, length: Int, isLast: Bool,
                                  compress: Bool, slot: inout Slot) throws {
        if compress {
            slot.input.count = 0
            slot.input.reserve(length)
            try read(entry, root: root, at: offset, length: length, isLast: isLast, into: &slot.input)
            slot.crc = checksum(slot.input)
            try deflatePiece(slot.input, isLast: isLast, into: &slot.output)
        } else {
            slot.output.reserve(length)
            try read(entry, root: root, at: offset, length: length, isLast: isLast, into: &slot.output)
            slot.crc = checksum(slot.output)
        }
    }

    private static func checksum(_ buffer: Buffer) -> UInt32 {
        UInt32(truncatingIfNeeded: crc32(0, buffer.base, uInt(buffer.count)))
    }

    /// Reads part of a file into an empty buffer. The file must still be exactly as long as when it was listed.
    private static func read(_ entry: Entry, root: String, at offset: UInt64, length: Int, isLast: Bool,
                             into buffer: inout Buffer) throws {
        let fd = withPath(of: entry, root: root) { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { throw posixError(displayName(entry)) }
        defer { close(fd) }
        while buffer.count < length {
            let count = pread(fd, buffer.base + buffer.count, length - buffer.count, off_t(offset) + off_t(buffer.count))
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw posixError(displayName(entry)) }
            guard count > 0 else { throw changed(entry) }
            buffer.count += count
        }
        if isLast {
            var status = stat()
            guard fstat(fd, &status) == 0, UInt64(status.st_size) == entry.size else { throw changed(entry) }
        }
    }

    /// Appends one piece of a raw deflate stream. Every piece but the last ends on a byte boundary (Z_SYNC_FLUSH), so
    /// pieces made on different threads join into one valid stream.
    private static func deflatePiece(_ input: Buffer, isLast: Bool, into output: inout Buffer) throws {
        var stream = z_stream()
        guard deflateInit2_(&stream, 1, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
                            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw AppError("Couldn't compress the IPA.")
        }
        defer { deflateEnd(&stream) }
        let space = Int(deflateBound(&stream, uLong(input.count))) + 64
        output.reserve(output.count + space)
        stream.next_in = input.base
        stream.avail_in = uInt(input.count)
        stream.next_out = output.base + output.count
        stream.avail_out = uInt(space)
        let result = deflate(&stream, isLast ? Z_FINISH : Z_SYNC_FLUSH)
        guard result == (isLast ? Z_STREAM_END : Z_OK), stream.avail_in == 0, stream.avail_out > 0 else {
            throw AppError("Couldn't compress the IPA.")
        }
        output.count += space - Int(stream.avail_out)
    }

    // MARK: - Headers

    private static func appendLocalHeader(_ entry: Entry, to buffer: inout Buffer) {
        buffer.append(UInt32(0x0403_4B50))
        buffer.append(UInt16(entry.isZIP64 ? 45 : 20))
        appendCommonFields(entry, to: &buffer)
        buffer.append(UInt16(entry.isZIP64 ? 20 : 0))
        appendName(entry, to: &buffer)
        if entry.isZIP64 {
            buffer.append(UInt16(1))
            buffer.append(UInt16(16))
            buffer.append(entry.size)
            buffer.append(entry.compressedSize)
        }
    }

    private static func appendCentralHeader(_ entry: Entry, to buffer: inout Buffer) {
        let farOffset = entry.offset >= UInt64(UInt32.max)
        let extra = (entry.isZIP64 ? 16 : 0) + (farOffset ? 8 : 0)
        buffer.append(UInt32(0x0201_4B50))
        buffer.append(UInt16(789)) // made on Unix, so the modes below apply
        buffer.append(UInt16(extra > 0 ? 45 : 20))
        appendCommonFields(entry, to: &buffer)
        buffer.append(UInt16(extra > 0 ? extra + 4 : 0))
        buffer.append(UInt16(0)) // comment
        buffer.append(UInt16(0)) // disk
        buffer.append(UInt16(0)) // internal attributes
        buffer.append(UInt32(entry.mode) << 16)
        buffer.append(farOffset ? UInt32.max : UInt32(entry.offset))
        appendName(entry, to: &buffer)
        if extra > 0 {
            buffer.append(UInt16(1))
            buffer.append(UInt16(extra))
            if entry.isZIP64 {
                buffer.append(entry.size)
                buffer.append(entry.compressedSize)
            }
            if farOffset { buffer.append(entry.offset) }
        }
    }

    /// Flags to name length, which both headers share.
    private static func appendCommonFields(_ entry: Entry, to buffer: inout Buffer) {
        buffer.append(UInt16(1 << 11)) // UTF-8 names
        buffer.append(UInt16(entry.deflated ? 8 : 0))
        buffer.append(entry.time)
        buffer.append(entry.date)
        buffer.append(entry.crc)
        buffer.append(entry.isZIP64 ? UInt32.max : UInt32(entry.compressedSize))
        buffer.append(entry.isZIP64 ? UInt32.max : UInt32(entry.size))
        buffer.append(UInt16(entry.nameLength))
    }

    private static func appendName(_ entry: Entry, to buffer: inout Buffer) {
        entry.name.withUnsafeBytes { buffer.append(UnsafeRawBufferPointer(rebasing: $0[..<entry.nameLength])) }
    }

    private static func appendEnd(entryCount: Int, size: UInt64, offset: UInt64, to buffer: inout Buffer) {
        let count = UInt64(entryCount)
        if count >= UInt64(UInt16.max) || size >= UInt64(UInt32.max) || offset >= UInt64(UInt32.max) {
            buffer.append(UInt32(0x0606_4B50))
            buffer.append(UInt64(44))
            buffer.append(UInt16(789))
            buffer.append(UInt16(45))
            buffer.append(UInt32(0))
            buffer.append(UInt32(0))
            buffer.append(count)
            buffer.append(count)
            buffer.append(size)
            buffer.append(offset)
            buffer.append(UInt32(0x0706_4B50))
            buffer.append(UInt32(0))
            buffer.append(offset + size)
            buffer.append(UInt32(1))
        }
        buffer.append(UInt32(0x0605_4B50))
        buffer.append(UInt16(0))
        buffer.append(UInt16(0))
        buffer.append(UInt16(clamping: count))
        buffer.append(UInt16(clamping: count))
        buffer.append(UInt32(clamping: size))
        buffer.append(UInt32(clamping: offset))
        buffer.append(UInt16(0))
    }

    // MARK: - Helpers

    private static func withPath<Result>(of entry: Entry, root: String, _ body: (UnsafePointer<CChar>) -> Result) -> Result {
        var path = Array(root.utf8CString.dropLast())
        path.append(CChar(UInt8(ascii: "/")))
        path.append(contentsOf: entry.name)
        return path.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    private static func writeAll(_ fd: Int32, _ base: UnsafePointer<UInt8>, _ count: Int) throws {
        var written = 0
        while written < count {
            let result = Darwin.write(fd, base + written, count - written)
            if result < 0, errno == EINTR { continue }
            guard result > 0 else { throw posixError("the IPA") }
            written += result
        }
    }

    private static func displayName(_ entry: Entry) -> String { String(cString: entry.name) }

    private static func changed(_ entry: Entry) -> AppError {
        AppError("\(displayName(entry)) changed while it was being packaged.")
    }

    private static func posixError(_ what: String) -> AppError {
        AppError("Couldn't package \(what): \(String(cString: strerror(errno)))")
    }
}
