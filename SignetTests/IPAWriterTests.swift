import XCTest
import ZIPFoundation
@testable import Signet

/// Packaging and unpacking apps on several threads.
final class IPAWriterTests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    override func setUpWithError() throws {
        Paths.prepare()
        root = try Paths.newTempDirectory()
    }

    override func tearDown() { try? fm.removeItem(at: root) }

    /// An app with what packaging has to get right: small, empty and large files, modes, links and non-ASCII names.
    private func makePayload() throws -> URL {
        let payload = root.appendingPathComponent("Payload", isDirectory: true)
        let app = payload.appendingPathComponent("Tést 日本.app", isDirectory: true)
        try fm.createDirectory(at: app.appendingPathComponent("Empty.bundle"), withIntermediateDirectories: true)
        try fm.createDirectory(at: app.appendingPathComponent("en.lproj"), withIntermediateDirectories: true)
        // Over two pieces long, ending partway through one, and only half of it compressible.
        var large = Data(repeating: 7, count: 1_300_000)
        large.append(contentsOf: (0..<1_300_001).map { _ in UInt8.random(in: 0...255) })
        try large.write(to: app.appendingPathComponent("Test"))
        try Data(repeating: 1, count: 2 << 20).write(to: app.appendingPathComponent("exact")) // whole pieces only
        try Data().write(to: app.appendingPathComponent("empty"))
        for index in 0..<600 { // more than one group
            try Data("file \(index)".utf8).write(to: app.appendingPathComponent("en.lproj/\(index).strings"))
        }
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: app.appendingPathComponent("Test").path)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: app.appendingPathComponent("exact").path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_709_210_096)],
                             ofItemAtPath: app.appendingPathComponent("empty").path) // 29 February 2024
        try fm.createSymbolicLink(atPath: app.appendingPathComponent("link").path, withDestinationPath: "en.lproj/0.strings")
        return payload
    }

    private struct Listed: Equatable {
        let type: Entry.EntryType, size: UInt64, checksum: UInt32, mode: NSNumber?, date: Date?
    }

    private func list(_ url: URL) throws -> [String: Listed] {
        let archive = try Archive(url: url, accessMode: .read)
        var result: [String: Listed] = [:]
        for entry in archive {
            XCTAssertNil(result[entry.path], "\(entry.path) is listed twice")
            // Folders' times change as files are added to them.
            let date = entry.type == .directory ? nil : entry.fileAttributes[.modificationDate] as? Date
            result[entry.path] = Listed(type: entry.type, size: entry.uncompressedSize, checksum: entry.checksum,
                                        mode: entry.fileAttributes[.posixPermissions] as? NSNumber, date: date)
        }
        XCTAssertEqual(archive.declaredEntryCount, UInt64(result.count))
        return result
    }

    func testMatchesZIPFoundationAndUnpacksToTheSameFiles() throws {
        let payload = try makePayload()
        let reference = root.appendingPathComponent("reference.ipa")
        try fm.zipItem(at: payload, to: reference, shouldKeepParent: true, compressionMethod: .none)
        let expected = try list(reference)
        for compress in [false, true] {
            let ipa = root.appendingPathComponent("\(compress).ipa")
            try IPAWriter.zip(payload, to: ipa, compress: compress)
            XCTAssertEqual(try list(ipa), expected, "compress: \(compress)")
            XCTAssertEqual(fm.fileSize(at: ipa) < fm.fileSize(at: reference) * 2 / 3, compress)

            // Unpacked by Signet and, as a second opinion, by ZIPFoundation alone.
            let mine = root.appendingPathComponent("mine-\(compress)"), other = root.appendingPathComponent("other-\(compress)")
            try ArchiveBudget.unzip(ipa, to: mine)
            try fm.createDirectory(at: other, withIntermediateDirectories: true)
            try fm.unzipItem(at: ipa, to: other)
            for folder in [mine, other] {
                XCTAssertTrue(fm.contentsEqual(atPath: payload.path, andPath: folder.appendingPathComponent("Payload").path))
                let app = folder.appendingPathComponent("Payload/Tést 日本.app")
                XCTAssertEqual(try fm.attributesOfItem(atPath: app.appendingPathComponent("Test").path)[.posixPermissions] as? Int, 0o755)
                XCTAssertEqual(try fm.attributesOfItem(atPath: app.appendingPathComponent("exact").path)[.posixPermissions] as? Int, 0o600)
                XCTAssertEqual(try fm.attributesOfItem(atPath: app.appendingPathComponent("empty").path)[.modificationDate] as? Date,
                               Date(timeIntervalSince1970: 1_709_210_096))
                XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: app.appendingPathComponent("link").path), "en.lproj/0.strings")
            }
        }
    }

    func testFailuresLeaveNothingBehindAndNeverReplaceAFile() throws {
        let payload = try makePayload()
        let ipa = root.appendingPathComponent("out.ipa")
        try Data("keep".utf8).write(to: ipa)
        XCTAssertThrowsError(try IPAWriter.zip(payload, to: ipa, compress: false))
        XCTAssertEqual(try Data(contentsOf: ipa), Data("keep".utf8))

        let pipe = payload.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(pipe.path, 0o644), 0)
        let other = root.appendingPathComponent("other.ipa")
        XCTAssertThrowsError(try IPAWriter.zip(payload, to: other, compress: false))
        try fm.removeItem(at: pipe)
        let locked = payload.appendingPathComponent("locked")
        try Data("x".utf8).write(to: locked)
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        XCTAssertThrowsError(try IPAWriter.zip(payload, to: other, compress: false))
        XCTAssertFalse(fm.fileExists(atPath: other.path))
    }

    func testMoreFilesThanAClassicArchiveCanCount() throws {
        let payload = root.appendingPathComponent("Payload", isDirectory: true)
        try fm.createDirectory(at: payload, withIntermediateDirectories: true)
        // Links are the quickest to make: 65,536 of them plus the folder.
        DispatchQueue.concurrentPerform(iterations: 65_536) { symlink("x", payload.path + "/\($0)") }
        let ipa = root.appendingPathComponent("many.ipa")
        try IPAWriter.zip(payload, to: ipa, compress: true)
        let archive = try Archive(url: ipa, accessMode: .read)
        XCTAssertEqual(archive.declaredEntryCount, 65_537)
        XCTAssertNoThrow(try ArchiveBudget.ipa.validate(archive))
    }

    func testDatesArchivesCannotHoldAreClamped() {
        XCTAssertTrue(IPAWriter.dosDate(0) == (33, 0)) // 1 January 1980
        XCTAssertTrue(IPAWriter.dosDate(.max) == IPAWriter.dosDate(4_102_444_799))
        XCTAssertTrue(IPAWriter.dosDate(.min) == (33, 0))
    }

    // MARK: - Unpacking

    private func archive(_ entries: [(path: String, type: Entry.EntryType, data: String)]) throws -> URL {
        let url = root.appendingPathComponent(UUID().uuidString + ".zip")
        let archive = try Archive(url: url, accessMode: .create)
        for entry in entries {
            let data = Data(entry.data.utf8)
            try archive.addEntry(with: entry.path, type: entry.type, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<(Int(position) + size))
            }
        }
        return url
    }

    func testUnpackingRefusesUnsafeAndRepeatedPaths() throws {
        for (name, entries) in [
            "up": [("a/../../escaped", .file, "x")],
            "zero byte": [("a/..\0/../escaped", .file, "x")],
            "repeated": [("a/b", .file, "1"), ("a/b", .file, "2")],
            "repeated by another spelling": [("a/b", .file, "1"), ("a//./b", .file, "2")],
            "file and folder": [("a", .file, "1"), ("a/b", .file, "2")],
            "link out, written through": [("a", .symlink, "../.."), ("a/escaped", .file, "x")],
            "link out": [("a", .symlink, "/etc")],
        ] as [String: [(String, Entry.EntryType, String)]] {
            let out = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            XCTAssertThrowsError(try ArchiveBudget.unzip(archive(entries.map { (path: $0.0, type: $0.1, data: $0.2) }), to: out), name)
        }
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("escaped").path))
    }

    func testUnpackingWontWriteThroughALinkAlreadyInTheFolder() throws {
        let out = root.appendingPathComponent("out"), outside = root.appendingPathComponent("outside")
        for folder in [out, outside] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        try fm.createSymbolicLink(at: out.appendingPathComponent("a"), withDestinationURL: outside)
        XCTAssertThrowsError(try ArchiveBudget.unzip(archive([("a/file", .file, "x")]), to: out))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: outside.path), [])
    }

    func testUnpackingAFileUnderALinkInTheArchive() throws {
        // Unusual but valid: the link is made first, then a file is added through it, inside the same folder.
        let out = root.appendingPathComponent("out")
        try ArchiveBudget.unzip(archive([("A/", .directory, ""), ("Current", .symlink, "A"), ("Current/file", .file, "x")]), to: out)
        XCTAssertEqual(try String(contentsOf: out.appendingPathComponent("A/file"), encoding: .utf8), "x")
    }

    func testUnpackingSplitsPathsAsTheFileSystemDoes() throws {
        // To Swift, a slash and a combining accent after it are one character; to the file system it's still a slash.
        let parent = root.appendingPathComponent("parent"), out = parent.appendingPathComponent("out")
        for path in ["../\u{301}x/evil", "a/../\u{301}x/../\u{301}y/evil"] {
            XCTAssertThrowsError(try ArchiveBudget.unzip(archive([(path, .file, "x")]), to: out), path)
            XCTAssertThrowsError(try ArchiveBudget.checkContained(out.appendingPathComponent(path), in: out), path)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: parent.path).filter { $0 != "out" }, [])
        try ArchiveBudget.unzip(archive([("A/\u{301}x", .file, "1"), ("\u{301}B/\u{200D}c/d", .file, "2")]), to: out)
        XCTAssertEqual(try String(contentsOfFile: out.path + "/A/\u{301}x", encoding: .utf8), "1")
        XCTAssertEqual(try String(contentsOfFile: out.path + "/\u{301}B/\u{200D}c/d", encoding: .utf8), "2")
    }

    func testUnpackingDeepFolders() throws {
        XCTAssertThrowsError(try ArchiveBudget.unzip(archive([(String(repeating: "a/", count: 20_000) + "b", .file, "x")]),
                                                     to: root.appendingPathComponent("long")))
        // Past the limit for listing folders, entries are unpacked one at a time, here through a link and all.
        let deep = String(repeating: "a/", count: 200) + "file"
        let zip = try archive([(deep, .file, "x"), ("link", .symlink, "a"), ("b/file", .file, "y")])
        let limits = [20_000, 10_000_000] // the folders take about 50,000
        XCTAssertLessThan(try Archive(url: zip, accessMode: .read).reduce(0) { $0 + $1.headerDataCount }, limits[0])
        for limit in limits {
            let out = root.appendingPathComponent("out\(limit)")
            try ArchiveBudget.unzip(zip, to: out, retainedLimit: limit)
            XCTAssertEqual(try String(contentsOfFile: out.path + "/" + deep, encoding: .utf8), "x")
            XCTAssertEqual(try String(contentsOfFile: out.path + "/b/file", encoding: .utf8), "y")
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: out.path + "/link"), "a")
        }
    }

    func testUnpackingAnArchiveWithOversizedHeaders() throws {
        // 600 entries sharing one local header with a 64 KB extra field and 60 KB central comments: about 72 MB kept.
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        let count = 600, extra = Data(count: 65_532), comment = Data(count: 60_000), body = Data("x".utf8)
        let checksum = body.crc32(checksum: 0)
        var zip = bytes(UInt32(0x0403_4B50)) + bytes(UInt16(20)) + Data(count: 8) + bytes(checksum) + bytes(UInt32(1)) + bytes(UInt32(1))
        zip += bytes(UInt16(4)) + bytes(UInt16(extra.count)) + Data("0000".utf8) + extra + body
        let start = zip.count
        for index in 0..<count {
            zip += bytes(UInt32(0x0201_4B50)) + bytes(UInt16(20)) + bytes(UInt16(20)) + Data(count: 8) + bytes(checksum)
            zip += bytes(UInt32(1)) + bytes(UInt32(1)) + bytes(UInt16(4)) + bytes(UInt16(0)) + bytes(UInt16(comment.count))
            zip += Data(count: 12) + Data(String(format: "%04d", index).utf8) + comment
        }
        let size = zip.count - start
        zip += bytes(UInt32(0x0605_4B50)) + Data(count: 4) + bytes(UInt16(count)) + bytes(UInt16(count))
        zip += bytes(UInt32(size)) + bytes(UInt32(start)) + bytes(UInt16(0))
        let url = root.appendingPathComponent("headers.zip"), out = root.appendingPathComponent("out")
        try zip.write(to: url)
        let kept = try Archive(url: url, accessMode: .read).reduce(0) { $0 + $1.headerDataCount }
        XCTAssertGreaterThan(kept, ArchiveBudget.retainedHeaderLimit)
        try ArchiveBudget.unzip(url, to: out)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: out.path).count, count)
        XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent("0599")), body)
    }

    // MARK: - Listing

    func testListingNamesStartAfterTheLastSlash() throws {
        let folder = root.appendingPathComponent("listed")
        XCTAssertEqual(mkdir(folder.path, 0o755), 0)
        XCTAssertEqual(mkdir(folder.path + "/A.app", 0o755), 0)
        XCTAssertEqual(mkdir(folder.path + "/A.app/\u{301}b", 0o755), 0)
        let item = try XCTUnwrap(FolderListing(of: folder).items.last)
        XCTAssertEqual(item.name, "\u{301}b")
        XCTAssertEqual(item.parentName, "A.app")
        XCTAssertEqual(item.pathExtension, "")
    }

    func testListingMatchesFileManager() throws {
        let payload = try makePayload()
        let listing = FolderListing(of: payload)
        XCTAssertTrue(listing.isComplete)
        XCTAssertEqual(Set(listing.items.map(\.path)), Set(try fm.subpathsOfDirectory(atPath: payload.path)))
        for item in listing.items {
            let url = listing.url(item)
            XCTAssertEqual(String(item.name), url.lastPathComponent)
            XCTAssertEqual(item.pathExtension, url.pathExtension)
            let type = try fm.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
            XCTAssertEqual(type, [.file: .typeRegular, .folder: .typeDirectory, .link: .typeSymbolicLink][item.kind])
        }
        XCTAssertFalse(FolderListing(of: root.appendingPathComponent("missing")).isComplete)
    }
}
