import XCTest
@testable import Signet

final class SourceUpdatesTests: XCTestCase {
    private func app(_ bundleID: String, _ version: String, kind: LibraryApp.Kind = .imported,
                     originalBundleID: String? = nil, sourceURL: String? = nil) -> LibraryApp {
        var app = LibraryApp(kind: kind, name: "App", bundleID: bundleID, version: version, build: "1",
                             appFolderName: "App.app", size: 0)
        app.originalBundleID = originalBundleID
        app.sourceURL = sourceURL
        return app
    }

    private func offer(_ bundleID: String?, _ version: String, source: String = "Repo",
                       url: String = "https://example.com/app.ipa", older: [String: String] = [:]) -> (sourceName: String, app: SourceApp) {
        var versions = [SourceAppVersion(version: version, downloadURL: URL(string: url))]
        versions += older.sorted { $0.key > $1.key }.map { SourceAppVersion(version: $0.key, downloadURL: URL(string: $0.value)) }
        return (source, SourceApp(name: "Remote", bundleIdentifier: bundleID, versions: versions))
    }

    func testVersionComparison() {
        XCTAssertEqual(SourceUpdates.compare("1.10", "1.9"), .orderedDescending)
        XCTAssertEqual(SourceUpdates.compare("v2.0", "2.0"), .orderedSame)
        XCTAssertEqual(SourceUpdates.compare("2", "2.0.0"), .orderedSame)
        XCTAssertEqual(SourceUpdates.compare("2.0.1", "2.0"), .orderedDescending)
        XCTAssertEqual(SourceUpdates.compare("1.2.3", "1.12"), .orderedAscending)
    }

    func testFindsNewerVersion() throws {
        let updates = SourceUpdates.find(library: [app("com.a", "1.0")], offers: [offer("com.a", "1.1")])
        let update = try XCTUnwrap(updates["com.a"])
        XCTAssertEqual(update.localVersion, "1.0")
        XCTAssertEqual(update.remoteVersion, "1.1")
        XCTAssertEqual(update.downloadURL.absoluteString, "https://example.com/app.ipa")
    }

    func testNoUpdateWhenCurrentOrNewer() {
        XCTAssertTrue(SourceUpdates.find(library: [app("com.a", "1.1")], offers: [offer("com.a", "1.1")]).isEmpty)
        XCTAssertTrue(SourceUpdates.find(library: [app("com.a", "2.0")], offers: [offer("com.a", "1.9")]).isEmpty)
        XCTAssertTrue(SourceUpdates.find(library: [app("com.a", "1.0")], offers: [offer("com.b", "9.0")]).isEmpty)
        XCTAssertTrue(SourceUpdates.find(library: [app("com.a", "1.0")], offers: [offer(nil, "9.0")]).isEmpty)
    }

    func testSignedCopiesMatchByOriginalBundleID() {
        // A PPQ suffix or chosen bundle ID changes the signed app's ID; the original still matches.
        let signed = app("com.a.k3x9qa", "1.0", kind: .signed, originalBundleID: "com.a")
        XCTAssertNotNil(SourceUpdates.find(library: [signed], offers: [offer("com.a", "1.1")])["com.a"])
    }

    func testNewestCopyInLibraryCounts() {
        // An imported 1.1 next to a signed 1.0 means the update was already downloaded.
        let library = [app("com.a", "1.0", kind: .signed, originalBundleID: "com.a"), app("com.a", "1.1")]
        XCTAssertTrue(SourceUpdates.find(library: library, offers: [offer("com.a", "1.1")]).isEmpty)
    }

    func testPrefersTheSourceTheAppCameFrom() throws {
        let library = [app("com.a", "1.0", sourceURL: "https://mine.example/a-1.0.ipa")]
        let offers = [
            offer("com.a", "5.0", source: "Other", url: "https://other.example/a.ipa"),
            offer("com.a", "1.2", source: "Mine", url: "https://mine.example/a-1.2.ipa",
                  older: ["1.0": "https://mine.example/a-1.0.ipa"]),
        ]
        let update = try XCTUnwrap(SourceUpdates.find(library: library, offers: offers)["com.a"])
        XCTAssertEqual(update.sourceName, "Mine")
        XCTAssertEqual(update.remoteVersion, "1.2")
    }

    func testOtherwiseOffersTheNewest() throws {
        let offers = [offer("com.a", "1.2", source: "Old"), offer("com.a", "1.3", source: "New")]
        let update = try XCTUnwrap(SourceUpdates.find(library: [app("com.a", "1.0")], offers: offers)["com.a"])
        XCTAssertEqual(update.sourceName, "New")
    }

    func testExcludedAppsAreSkipped() {
        XCTAssertTrue(SourceUpdates.find(library: [app("com.a", "1.0")], offers: [offer("com.a", "1.1")],
                                         excluded: ["com.a"]).isEmpty)
    }

    func testUsesTheHighestBuildNotTheFirstListed() throws {
        // An older version republished more recently is listed first, but 2.0 is still the update.
        let remote = SourceApp(name: "Remote", bundleIdentifier: "com.a", versions: [
            SourceAppVersion(version: "1.0", date: "2026-11-30", downloadURL: URL(string: "https://example.com/1.0.ipa")),
            SourceAppVersion(version: "2.0", date: "2026-11-01", downloadURL: URL(string: "https://example.com/2.0.ipa")),
        ])
        let update = try XCTUnwrap(SourceUpdates.find(library: [app("com.a", "1.5")], offers: [("Repo", remote)])["com.a"])
        XCTAssertEqual(update.remoteVersion, "2.0")
        XCTAssertEqual(update.downloadURL.lastPathComponent, "2.0.ipa", "version and download come from the same build")
    }

    private func named(_ name: String, _ bundleID: String, _ builds: [(String, String, String?)]) -> (sourceName: String, app: SourceApp) {
        ("Repo", SourceApp(name: name, bundleIdentifier: bundleID, versions: builds.map {
            SourceAppVersion(version: $0.0, downloadURL: URL(string: "https://example.com/\($0.1).ipa"), variant: $0.2)
        }))
    }

    func testDifferentAppsSharingABundleIDAreNotUpdates() throws {
        var captions = app("boomer.Smart-Video", "13.45.0")
        captions.name = "Captions"
        let offers = [named("Captions", "boomer.Smart-Video", [("13.46.0", "captions", nil)]),
                      named("Widgy", "boomer.Smart-Video", [("27.0.1", "widgy", nil)])]
        let update = try XCTUnwrap(SourceUpdates.find(library: [captions], offers: offers)["boomer.Smart-Video"])
        XCTAssertEqual(update.remoteVersion, "13.46.0", "matched by name, not Widgy's higher version")

        var unknown = app("boomer.Smart-Video", "1.0")
        unknown.name = "Something Else"
        XCTAssertTrue(SourceUpdates.find(library: [unknown], offers: offers).isEmpty, "no guessing between different apps")
    }

    func testUpdatesStayOnTheDownloadedVariant() throws {
        let scanner = named("", "com.scan", [("23.0", "pro23", "Pro"), ("7.31", "vip731", "VIP"), ("7.30", "vip730", "VIP")])
        let vip = app("com.scan", "7.30", sourceURL: "https://example.com/vip730.ipa")
        let update = try XCTUnwrap(SourceUpdates.find(library: [vip], offers: [scanner])["com.scan"])
        XCTAssertEqual(update.remoteVersion, "7.31", "not the Pro variant's 23.0")
        XCTAssertEqual(update.downloadURL.lastPathComponent, "vip731.ipa")

        let imported = app("com.scan", "7.0")
        XCTAssertTrue(SourceUpdates.find(library: [imported], offers: [scanner]).isEmpty,
                      "with no way to tell which variant the library has, don't guess")
    }

    func testAnUnlabelledBuildIsItsOwnVariant() throws {
        let scanner = named("Scanner", "com.scan", [("8", "pro8", "Pro"), ("2", "std2", nil), ("1", "std1", nil)])
        let standard = app("com.scan", "1", sourceURL: "https://example.com/std1.ipa")
        let update = try XCTUnwrap(SourceUpdates.find(library: [standard], offers: [scanner])["com.scan"])
        XCTAssertEqual(update.remoteVersion, "2", "not the Pro build")
    }

    func testAnotherAppInTheLibraryDoesNotHideAnUpdate() throws {
        var captions = app("boomer.Smart-Video", "13")
        captions.name = "Captions"
        var widgy = app("boomer.Smart-Video", "27")
        widgy.name = "Widgy"
        let offers = [named("Captions", "boomer.Smart-Video", [("14", "captions", nil)]),
                      named("Widgy", "boomer.Smart-Video", [("27", "widgy", nil)])]
        let update = try XCTUnwrap(SourceUpdates.find(library: [captions, widgy], offers: offers)["boomer.Smart-Video"])
        XCTAssertEqual(update.remoteVersion, "14")
        XCTAssertEqual(update.localVersion, "13", "compared with Captions, not Widgy's 27")
    }

    func testLegacyDownloadCountsAsABuild() throws {
        var remote = SourceApp(name: "Remote", bundleIdentifier: "com.a", versions: [SourceAppVersion(version: "2")])
        remote.version = "3"
        remote.downloadURL = URL(string: "https://example.com/3.ipa")
        let update = try XCTUnwrap(SourceUpdates.find(library: [app("com.a", "1")], offers: [("Repo", remote)])["com.a"])
        XCTAssertEqual(update.remoteVersion, "3")
    }

    // MARK: - New builds of the same version (a tweak updated on the same base app)

    private let filterSource = UUID()

    private func redditFilter(_ label: String, date: String, file: String) -> SourceApp {
        SourceApp(name: "RedditFilter", bundleIdentifier: "com.reddit.Reddit", versions: [
            SourceAppVersion(version: "2026.46.0", date: date, downloadURL: URL(string: "https://example.com/\(file).ipa"),
                             marketingVersion: label)
        ])
    }

    private func installed(from app: SourceApp, file: String) -> LibraryApp {
        var copy = self.app("com.reddit.Reddit", "2026.46.0", sourceURL: "https://example.com/\(file).ipa")
        copy.name = "Reddit"
        copy.sourceOrigin = SourceOrigin(sourceID: filterSource, app: app, build: app.versions?.first)
        return copy
    }

    func testANewBuildOfTheSameVersionIsAnUpdate() throws {
        let old = redditFilter("1.4.0 (Reddit 2026.46.0)", date: "2026-11-17", file: "140")
        let new = redditFilter("1.4.1 (Reddit 2026.46.0)", date: "2026-11-25", file: "141")
        let offer = SourceOffer(sourceName: "RedditFilter", sourceID: filterSource, app: new)
        let update = try XCTUnwrap(SourceUpdates.find(library: [installed(from: old, file: "140")], offers: [offer])["com.reddit.Reddit"])
        XCTAssertEqual(update.localVersion, "1.4.0 (Reddit 2026.46.0)")
        XCTAssertEqual(update.remoteVersion, "1.4.1 (Reddit 2026.46.0)")
        XCTAssertEqual(update.downloadURL.lastPathComponent, "141.ipa")
        XCTAssertEqual(update.origin?.label, "1.4.1 (Reddit 2026.46.0)", "the update records where it came from too")

        XCTAssertTrue(SourceUpdates.find(library: [installed(from: new, file: "141")], offers: [offer]).isEmpty,
                      "not once that build is in the library")
        let moved = redditFilter("1.4.0 (Reddit 2026.46.0)", date: "2026-11-17", file: "140-mirror")
        XCTAssertTrue(SourceUpdates.find(library: [installed(from: old, file: "140")],
                                         offers: [SourceOffer(sourceName: "RedditFilter", sourceID: filterSource, app: moved)]).isEmpty,
                      "a build that only moved isn't newer")
    }

    func testSameVersionNeedsToKnowWhereTheCopyCameFrom() {
        var imported = app("com.reddit.Reddit", "2026.46.0")
        imported.name = "Reddit"
        imported.dateAdded = Date(timeIntervalSince1970: 0)
        let new = redditFilter("1.4.1 (Reddit 2026.46.0)", date: "2026-11-25", file: "141")
        XCTAssertTrue(SourceUpdates.find(library: [imported], offers: [SourceOffer(sourceName: "RedditFilter", sourceID: filterSource, app: new)]).isEmpty,
                      "an imported copy only gets higher versions")
    }

    func testACopyUpToDateWithItsSourceIsNotOfferedAnotherApp() {
        let current = redditFilter("1.4.1 (Reddit 2026.46.0)", date: "2026-11-25", file: "141")
        let plain = SourceApp(name: "Reddit", bundleIdentifier: "com.reddit.Reddit", versions: [
            SourceAppVersion(version: "2026.47.0", downloadURL: URL(string: "https://example.com/plain.ipa"))
        ])
        let offers = [SourceOffer(sourceName: "RedditFilter", sourceID: filterSource, app: current),
                      SourceOffer(sourceName: "Other", sourceID: UUID(), app: plain)]
        XCTAssertTrue(SourceUpdates.find(library: [installed(from: current, file: "141")], offers: offers).isEmpty,
                      "a plain Reddit from another source isn't an update to RedditFilter")
    }

    // MARK: - Review fixes for same-version releases

    private func feed(_ builds: [(version: String, file: String, date: String?)], name: String = "Tool") -> SourceApp {
        SourceApp(name: name, bundleIdentifier: "com.t", versions: builds.map {
            SourceAppVersion(version: $0.version, date: $0.date, downloadURL: URL(string: "https://example.com/\($0.file).ipa"))
        })
    }

    func testKeepingTheOldCopyAfterUpdatingDoesNotRepeatTheUpdate() {
        let source = UUID()
        let tool = feed([("2", "v2", "2026-02-01"), ("1", "v1", "2026-01-01")])
        let legacy = app("com.t", "1", sourceURL: "https://example.com/v1.ipa")
        var updated = app("com.t", "2", sourceURL: "https://example.com/v2.ipa")
        updated.sourceOrigin = SourceOrigin(sourceID: source, app: tool, build: tool.versions?.first)
        XCTAssertTrue(SourceUpdates.find(library: [legacy, updated],
                                         offers: [SourceOffer(sourceName: "Repo", sourceID: source, app: tool)]).isEmpty)
    }

    func testATrackedCopyWhoseSourceIsGoneIsNotOfferedAnotherApp() {
        let gone = feed([("1", "f1", "2026-01-01")], name: "RedditFilter")
        var copy = app("com.t", "1", sourceURL: "https://example.com/f1.ipa")
        copy.name = "Tool"
        copy.sourceOrigin = SourceOrigin(sourceID: UUID(), app: gone, build: gone.versions?.first)
        let plain = feed([("9", "plain", nil)])
        XCTAssertTrue(SourceUpdates.find(library: [copy], offers: [SourceOffer(sourceName: "Other", sourceID: UUID(), app: plain)]).isEmpty)
    }

    func testARenamedAppIsFoundAgainInItsSource() throws {
        let source = UUID()
        let before = feed([("1", "a1", "2026-01-01")], name: "Old Name")
        var copy = app("com.t", "1", sourceURL: "https://example.com/a1.ipa")
        copy.sourceOrigin = SourceOrigin(sourceID: source, app: before, build: before.versions?.first)
        let after = feed([("2", "a2", "2026-02-01")], name: "New Name")
        let update = try XCTUnwrap(SourceUpdates.find(library: [copy], offers: [SourceOffer(sourceName: "Repo", sourceID: source, app: after)])["com.t"])
        XCTAssertEqual(update.remoteVersion, "2")
    }

    func testAReuploadOfTheSameReleaseIsNotAnUpdate() {
        let source = UUID()
        let original = SourceApp(name: "RF", bundleIdentifier: "com.t", versions: [SourceAppVersion(
            version: "46", date: "2026-11-17", downloadURL: URL(string: "https://example.com/a.ipa"), marketingVersion: "1.4.1 (46)")])
        var copy = app("com.t", "46", sourceURL: "https://example.com/a.ipa")
        copy.sourceOrigin = SourceOrigin(sourceID: source, app: original, build: original.versions?.first)
        let mirrored = SourceApp(name: "RF", bundleIdentifier: "com.t", versions: [SourceAppVersion(
            version: "46", date: "2026-11-30", downloadURL: URL(string: "https://mirror.example.com/a.ipa"), marketingVersion: "1.4.1 (46)")])
        XCTAssertTrue(SourceUpdates.find(library: [copy], offers: [SourceOffer(sourceName: "RF", sourceID: source, app: mirrored)]).isEmpty,
                      "same marketing version, new date and link: still the same release")
    }

    func testEveryFeedListingAnOldDownloadIsConsidered() throws {
        let legacy = app("com.t", "1", sourceURL: "https://example.com/v1.ipa")
        let stale = feed([("1", "v1", "2026-01-01")])
        let fresh = feed([("2", "v2", "2026-02-01"), ("1", "v1", "2026-01-01")])
        let update = try XCTUnwrap(SourceUpdates.find(library: [legacy], offers: [
            SourceOffer(sourceName: "Stale", sourceID: UUID(), app: stale),
            SourceOffer(sourceName: "Fresh", sourceID: UUID(), app: fresh),
        ])["com.t"])
        XCTAssertEqual(update.sourceName, "Fresh", "the first feed with the old download doesn't hide the second's update")
    }

    func testASignedCopyWithAnEditedVersionStillGetsUpdates() throws {
        let source = UUID()
        let tool = feed([("1", "v1", "2026-01-01")])
        var signed = app("com.t", "999", kind: .signed, sourceURL: "https://example.com/v1.ipa")
        signed.sourceOrigin = SourceOrigin(sourceID: source, app: tool, build: tool.versions?.first)
        let newer = feed([("2", "v2", "2026-02-01")])
        let update = try XCTUnwrap(SourceUpdates.find(library: [signed], offers: [SourceOffer(sourceName: "Repo", sourceID: source, app: newer)])["com.t"])
        XCTAssertEqual(update.remoteVersion, "2", "compared by the source build's version, not the edited 999")
    }

    func testABuildDatedTheDayItWasDownloadedIsNotNewer() throws {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        NSTimeZone.default = TimeZone(identifier: "Asia/Tokyo")!
        var copy = app("com.t", "1", sourceURL: "https://example.com/v1.ipa")
        // 08:00 on 25 November in Tokyo is still the 24th in UTC.
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = .current
        copy.dateAdded = try XCTUnwrap(tokyo.date(from: DateComponents(year: 2026, month: 11, day: 25, hour: 8)))
        let tool = feed([("1", "v1b", "2026-11-25"), ("1", "v1", "2026-11-20")])
        XCTAssertTrue(SourceUpdates.find(library: [copy], offers: [SourceOffer(sourceName: "Repo", sourceID: UUID(), app: tool)]).isEmpty)
    }
}
