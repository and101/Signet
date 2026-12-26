import XCTest
@testable import Signet

@MainActor
final class DownloadTests: XCTestCase {
    private let url = URL(string: "https://127.0.0.1:9/app.ipa")!

    func testRateSmoothsStallsAndRestarts() {
        let download = LibraryStore.Download(url: url, name: "Test")
        download.update(received: 100, expected: 900, now: 0)
        download.update(received: 150, expected: 900, now: 0.5)
        XCTAssertNil(download.bytesPerSecond)
        download.update(received: 200, expected: 900, now: 1)
        XCTAssertEqual(download.bytesPerSecond, 100)
        XCTAssertEqual(download.secondsRemaining, 7)
        download.update(received: 400, expected: 900, now: 2)
        XCTAssertEqual(download.bytesPerSecond, 130)
        XCTAssertEqual(download.secondsRemaining, 4)
        download.update(received: 400, expected: 900, now: 5)
        XCTAssertNil(download.bytesPerSecond)
        XCTAssertNil(download.secondsRemaining)
        download.update(received: 410, expected: -1, now: 6)
        download.update(received: 420, expected: -1, now: 7)
        XCTAssertEqual(download.bytesPerSecond, 10)
        XCTAssertNil(download.secondsRemaining)
        download.begin(resuming: true)
        XCTAssertNil(download.bytesPerSecond)
        download.update(received: 500, expected: 900, now: 10)
        download.update(received: 550, expected: 900, now: 11)
        XCTAssertEqual(download.bytesPerSecond, 50)
        download.begin(resuming: false)
        XCTAssertNil(download.progress)
        XCTAssertEqual(download.received, 0)
    }

    func testPauseAndLateCompletionCannotReplaceRetry() async throws {
        let library = LibraryStore()
        library.downloadFeedback = { XCTFail("Unexpected feedback") }
        var failures = 0
        library.download(from: url, onImported: { _ in XCTFail() }, onFailed: { failures += 1 })
        let download = try XCTUnwrap(library.download(for: url))
        let old = download.attempt
        library.pause(download)
        library.pause(download)
        XCTAssertEqual(download.phase, .pausing)
        library.resume(download)
        XCTAssertEqual(download.phase, .pausing)
        library.didPause(download, attempt: old, data: nil)
        XCTAssertEqual(download.phase, .paused)
        XCTAssertTrue(download.canCancel)
        library.download(from: url)
        XCTAssertEqual(library.downloads.count, 1)
        library.resume(download)
        let retry = download.attempt
        XCTAssertNotEqual(old, retry)
        library.resume(download)
        library.didPause(download, attempt: old, data: nil)
        XCTAssertEqual(download.attempt, retry)
        XCTAssertEqual(download.phase, .starting)
        XCTAssertNotNil(download.onImported)
        XCTAssertEqual(failures, 0)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        await library.finish(download, attempt: old, file: file, status: 200, error: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNotNil(download.task)
        XCTAssertNotNil(download.onImported)
        XCTAssertNil(library.lastError)
        XCTAssertEqual(failures, 0)
        library.cancel(download)
        XCTAssertEqual(failures, 1)
    }

    func testCancelDuringPause() throws {
        let library = LibraryStore()
        library.downloadFeedback = { XCTFail("Unexpected feedback") }
        var failures = 0
        library.download(from: url, onFailed: { failures += 1 })
        let download = try XCTUnwrap(library.download(for: url))
        library.pause(download)
        library.cancel(download)
        library.didPause(download, attempt: download.attempt, data: nil)
        library.resume(download)
        library.cancel(download)
        XCTAssertEqual(failures, 1)
        XCTAssertNil(library.download(for: url))
        XCTAssertNil(library.lastError)
    }

    func testPauseWinsOverAQueuedCompletion() async throws {
        let library = LibraryStore()
        let download = LibraryStore.Download(url: url, name: "Test")
        library.downloads.append(download)
        download.phase = .pausing
        download.onFailed = { XCTFail("Pausing shouldn't fail the download") }
        download.onImported = { _ in XCTFail("Paused downloads shouldn't import") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: file)
        await library.finish(download, attempt: download.attempt, file: file, status: 200, error: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        library.didPause(download, attempt: download.attempt, data: nil)
        XCTAssertEqual(download.phase, .paused)
        XCTAssertNotNil(download.onFailed)
        XCTAssertNotNil(download.onImported)
        XCTAssertNil(library.lastError)
    }

    func testRejectedResumeRetriesPublishedURLOnce() async throws {
        let library = LibraryStore()
        let download = LibraryStore.Download(url: url, name: "Test")
        library.downloads.append(download)
        var failures = 0
        download.onFailed = { failures += 1 }
        download.update(received: 100, expected: 200)
        let old = download.attempt
        await library.finish(download, attempt: old, file: nil, status: 403, error: nil, resuming: true)
        XCTAssertNotEqual(download.attempt, old)
        XCTAssertEqual(download.task?.originalRequest?.url, url)
        XCTAssertEqual(download.task?.originalRequest?.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertEqual(download.received, 0)
        XCTAssertNil(library.lastError)
        XCTAssertEqual(failures, 0)
        download.task?.cancel()
        await library.finish(download, attempt: download.attempt, file: nil, status: 403, error: nil)
        XCTAssertNil(library.download(for: url))
        XCTAssertEqual(failures, 1)
        XCTAssertNotNil(library.lastError)
    }

    func testResumedFileMustIncludeThePrefix() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let response = HTTPURLResponse(url: url, statusCode: 206, httpVersion: nil,
                                       headerFields: ["Content-Range": "bytes 60-99/100", "Content-Length": "40"])
        try Data(count: 40).write(to: file)
        XCTAssertFalse(LibraryStore.completeResume(file: file, response: response))
        try Data(count: 100).write(to: file)
        XCTAssertTrue(LibraryStore.completeResume(file: file, response: response))
    }

    func testResumePolicyChecksBothAddresses() {
        let http = URL(string: "http://example.com/redirect")!
        XCTAssertTrue(DownloadPolicy.allowsResume(original: url, current: http, http: true))
        XCTAssertFalse(DownloadPolicy.allowsResume(original: url, current: http, http: false))
        XCTAssertFalse(DownloadPolicy.allowsResume(original: http, current: url, http: false))
        XCTAssertFalse(DownloadPolicy.allowsResume(original: url, current: nil))
        XCTAssertTrue(DownloadPolicy.allowsResume(original: url, current: url, http: false))
    }
}
