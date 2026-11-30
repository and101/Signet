import XCTest
@testable import Signet
import SwiftUI

final class SourceFormatTests: XCTestCase {
    private func decode(_ json: String) throws -> SourceRepository {
        try JSONDecoder().decode(SourceRepository.self, from: Data(json.utf8))
    }

    func testReadsNewsFeaturedAndScreenshots() throws {
        let repo = try decode("""
        {
          "name": "Repo", "tintColor": "#C8382A", "website": "https://example.com",
          "featuredApps": ["com.b", "com.missing"],
          "news": [
            {"title": "Hello", "identifier": "n1", "caption": "Welcome", "imageURL": "https://example.com/n.png", "appID": "com.a"},
            {"caption": "no title, skipped"}
          ],
          "apps": [
            {"name": "A", "bundleIdentifier": "com.a", "screenshots": ["https://example.com/1.png", {"imageURL": "https://example.com/2.png"}]},
            {"name": "B", "bundleIdentifier": "com.b", "screenshots": {"iphone": ["https://example.com/p.png"], "ipad": [{"imageURL": "https://example.com/t.png"}]}},
            {"name": "C", "bundleIdentifier": "com.c", "screenshotURLs": ["https://example.com/old.png"]},
            {"name": "D", "bundleIdentifier": "com.d", "screenshots": 42}
          ]
        }
        """)
        XCTAssertEqual(repo.news.map(\.title), ["Hello"], "a news item without a title is skipped, not the source")
        XCTAssertEqual(repo.news.first?.appID, "com.a")
        XCTAssertEqual(repo.featured.map(\.name), ["B"], "featured apps the source doesn't list are skipped")
        XCTAssertEqual(repo.website?.host, "example.com")
        XCTAssertEqual(repo.apps.count, 4, "an unreadable screenshots field doesn't drop the app")

        let a = repo.apps[0], b = repo.apps[1], c = repo.apps[2], d = repo.apps[3]
        XCTAssertEqual(a.screenshotList(iPad: false).map(\.lastPathComponent), ["1.png", "2.png"])
        XCTAssertEqual(b.screenshotList(iPad: false).map(\.lastPathComponent), ["p.png"])
        XCTAssertEqual(b.screenshotList(iPad: true).map(\.lastPathComponent), ["t.png"])
        XCTAssertEqual(a.screenshotList(iPad: true).map(\.lastPathComponent), ["1.png", "2.png"], "iPad falls back to iPhone shots")
        XCTAssertEqual(c.screenshotList(iPad: false).map(\.lastPathComponent), ["old.png"])
        XCTAssertEqual(d.screenshotList(iPad: false), [])
    }

    func testOlderSourcesStillDecode() throws {
        let repo = try decode(#"{"name": "Plain", "apps": [{"name": "A"}]}"#)
        XCTAssertEqual(repo.news, [])
        XCTAssertEqual(repo.featured, [])
        XCTAssertEqual(repo.apps.first?.screenshotList(iPad: false), [])
    }

    func testHexColours() {
        XCTAssertNotNil(Color(hex: "#C8382A"))
        XCTAssertNotNil(Color(hex: "c8382a"))
        XCTAssertNil(Color(hex: "#FFF"))
        XCTAssertNil(Color(hex: "red"))
        XCTAssertNil(Color(hex: nil))
    }

    func testReadsSourceDates() {
        let day = SourceDate.parse("2024-05-01")
        XCTAssertNotNil(day)
        XCTAssertNotNil(SourceDate.parse("2024-05-01T12:00:00-05:00"))
        XCTAssertNotNil(SourceDate.parse("2024-05-01T12:00:00.123Z"))
        XCTAssertEqual(SourceDate.parse("2024-05-01T12:00:00"), day, "no time zone: go by the day")
        XCTAssertEqual(SourceDate.parse("2024-05-01T17:00:00Z"), SourceDate.parse("2024-05-01T12:00:00-05:00"))
        XCTAssertNil(SourceDate.parse(nil))
        XCTAssertNil(SourceDate.parse(""))
        XCTAssertNil(SourceDate.parse("yesterday"))
        XCTAssertNil(SourceDate.parse("2024-13-01"))

        // Matches the system's ISO 8601 parser.
        let iso = ISO8601DateFormatter()
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let dayOnly = ISO8601DateFormatter()
        dayOnly.formatOptions = [.withFullDate]
        for string in ["1970-01-01T00:00:00Z", "2000-02-29T23:59:59+05:30", "2024-05-01T12:00:00-0800", "2026-11-30T08:15:00Z"] {
            XCTAssertEqual(SourceDate.parse(string), iso.date(from: string), string)
        }
        XCTAssertEqual(SourceDate.parse("2024-05-01T12:00:00.250Z"), fractional.date(from: "2024-05-01T12:00:00.250Z"))
        for string in ["1969-12-31", "2000-03-01", "2026-11-30", "2100-02-28"] {
            XCTAssertEqual(SourceDate.parse(string), dayOnly.date(from: string), string)
        }
    }

    func testMergesVersionsListedAsSeparateApps() throws {
        let repo = try decode("""
        {"apps": [
          {"name": "Captions", "bundleIdentifier": "com.cap", "version": "13.44", "versionDate": "2026-11-18",
           "downloadURL": "https://example.com/13.44.ipa", "localizedDescription": "Injected with Pro"},
          {"name": "Captions", "bundleIdentifier": "com.cap", "version": "13.45", "versionDate": "2026-11-25",
           "downloadURL": "https://example.com/13.45.ipa", "localizedDescription": "Injected with Premium"},
          {"name": "Widgy", "bundleIdentifier": "com.cap", "version": "2.0", "versionDate": "2026-11-20",
           "downloadURL": "https://example.com/widgy.ipa"},
          {"name": "PicsArt", "bundleIdentifier": "com.pa", "version": "1", "versionDate": "2026-01-01",
           "downloadURL": "https://example.com/pa1.ipa", "localizedDescription": "Same"},
          {"name": "Picsart", "bundleIdentifier": "com.pa", "version": "2", "versionDate": "2026-02-01",
           "downloadURL": "https://example.com/pa2.ipa", "localizedDescription": "Same"},
          {"name": "Modern", "bundleIdentifier": "com.m", "versions": [{"version": "1.1", "date": "2026-03-01"}]},
          {"name": "Modern", "bundleIdentifier": "com.m", "versions": [{"version": "1.2", "date": "2026-04-01"}]},
          {"name": "Undated", "bundleIdentifier": "com.u", "version": "1", "downloadURL": "https://example.com/u1.ipa"},
          {"name": "Undated", "bundleIdentifier": "com.u", "version": "2", "downloadURL": "https://example.com/u2.ipa"},
          {"name": "Solo", "bundleIdentifier": "com.s", "version": "3"}
        ]}
        """)
        XCTAssertEqual(repo.apps.map(\.name), ["Captions", "Widgy", "Picsart", "Modern", "Undated", "Solo"],
                       "an app that only shares a bundle ID stays apart; a name differing only in case merges")
        XCTAssertEqual(Set(repo.apps.map(\.id)).count, repo.apps.count)

        let captions = repo.apps[0]
        XCTAssertEqual(captions.versions?.map(\.version), ["13.45", "13.44"], "newest first")
        XCTAssertEqual(captions.latestVersion, "13.45")
        XCTAssertEqual(captions.latestDownloadURL?.lastPathComponent, "13.45.ipa")
        XCTAssertEqual(captions.versions?.map(\.variant), ["Injected with Premium", "Injected with Pro"],
                       "descriptions that differ become each build's variant")

        let picsart = repo.apps[2]
        XCTAssertEqual(picsart.versions?.map(\.version), ["2", "1"])
        XCTAssertEqual(picsart.versions?.compactMap(\.localizedDescription), [], "a shared description stays the app's")
        XCTAssertEqual(picsart.localizedDescription, "Same")

        XCTAssertEqual(repo.apps[3].versions?.map(\.version), ["1.1", "1.2"], "version lists keep their source's order")
        XCTAssertEqual(repo.apps[4].versions?.map(\.version), ["2", "1"], "undated builds go by version number")
        XCTAssertNil(repo.apps[5].versions, "a single entry is left as it is")
    }

    func testSortsListingsByNameOrDate() throws {
        let one = SavedSource(url: URL(string: "https://one.example")!, name: "One")
        let two = SavedSource(url: URL(string: "https://two.example")!, name: "Two")
        let apps = try decode("""
        {"apps": [
          {"name": "beta", "bundleIdentifier": "com.b", "versions": [{"version": "2", "date": "2024-03-01"}]},
          {"name": "Alpha", "bundleIdentifier": "com.a", "versionDate": "2024-01-01T10:00:00Z"},
          {"name": "Undated", "bundleIdentifier": "com.u"},
          {"name": "Garbled", "bundleIdentifier": "com.g", "versionDate": "soon"},
          {"name": "Gamma", "bundleIdentifier": "com.c", "versions": [{"version": "1", "date": "2024-02-01"}]}
        ]}
        """).apps
        let newerAlpha = try decode("""
        {"apps": [{"name": "Alpha", "bundleIdentifier": "com.a", "versionDate": "2024-06-01"}]}
        """).apps
        let listings = apps.map { SourceListing(source: two, app: $0) } + newerAlpha.map { SourceListing(source: one, app: $0) }

        let byName = listings.sorted(by: .name)
        XCTAssertEqual(byName.map(\.app.name), ["Alpha", "Alpha", "beta", "Gamma", "Garbled", "Undated"]
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }, "every source's copy is listed")
        XCTAssertEqual(byName.prefix(2).map(\.source.name), ["One", "Two"], "the same name sorts by source")
        XCTAssertEqual(Set(listings.map(\.id)).count, listings.count)

        let byDate = listings.sorted(by: .date)
        XCTAssertEqual(byDate.map(\.app.name), ["Alpha", "beta", "Gamma", "Alpha", "Garbled", "Undated"],
                       "newest first, undated last by name")
        XCTAssertEqual(byDate.first?.source.name, "One")
    }

    func testReadsAppDetailsLeniently() throws {
        let repo = try decode("""
        {"apps": [
          {"name": "Full", "bundleIdentifier": "com.f", "developerName": "", "subtitle": " ",
           "localizedDescription": "Injected with Pro\\nMore lines", "category": "utilities", "minOSVersion": "15.0",
           "versions": [{"version": "2.0", "buildVersion": "41", "minOSVersion": "16.0", "date": "2026-11-01"}],
           "appPermissions": {
             "entitlements": ["com.apple.developer.healthkit", {"name": "keychain-access-groups"}, 7],
             "privacy": {"NSCameraUsageDescription": "Scan documents", "NSPhotoLibraryAddUsageDescription": "Save"}
           }},
          {"name": "Odd", "bundleIdentifier": "com.o", "category": 5, "appPermissions": "none",
           "versions": [{"version": "1", "buildVersion": 3}]},
          {"name": "ListPrivacy", "bundleIdentifier": "com.l", "minOSVersion": "14.0",
           "appPermissions": {"privacy": [{"name": "NSMicrophoneUsageDescription", "usageDescription": "Record"}]}}
        ]}
        """)
        XCTAssertEqual(repo.apps.map(\.name), ["Full", "Odd", "ListPrivacy"], "odd field types don't drop an app")

        let full = repo.apps[0]
        XCTAssertNil(full.developerName.nonEmpty)
        XCTAssertEqual(full.summary, "Injected with Pro", "a blank subtitle falls back to the description's first line")
        XCTAssertEqual(full.category?.value, "utilities")
        XCTAssertEqual(full.latestBuild, "41")
        XCTAssertEqual(full.minimumOS, "16.0", "the version's minimum wins over the app's")
        XCTAssertEqual(full.appPermissions?.entitlements, ["com.apple.developer.healthkit", "keychain-access-groups"])
        XCTAssertEqual(full.appPermissions?.privacy.map(\.displayName), ["Camera", "Photo Library Add"])
        XCTAssertEqual(full.appPermissions?.privacy.first?.usageDescription, "Scan documents")

        let odd = repo.apps[1]
        XCTAssertNil(odd.category?.value)
        XCTAssertNil(odd.latestBuild)
        XCTAssertEqual(odd.appPermissions?.isEmpty ?? true, true)
        XCTAssertNil(odd.summary)

        let list = repo.apps[2]
        XCTAssertEqual(list.minimumOS, "14.0")
        XCTAssertEqual(list.appPermissions?.privacy.map(\.displayName), ["Microphone"])
    }

    func testMergeEdgeCases() throws {
        let repo = try decode("""
        {"apps": [
          {"name": "Reader", "developerName": "One", "downloadURL": "https://example.com/one.ipa"},
          {"name": "Reader", "developerName": "Two", "downloadURL": "https://example.com/two.ipa"},
          {"name": "Old", "bundleIdentifier": "com.o", "version": "1.0", "downloadURL": "https://example.com/1.ipa"},
          {"name": "Old", "bundleIdentifier": "com.o", "version": "2.0", "downloadURL": "https://example.com/2.ipa"},
          {"name": "Variant", "bundleIdentifier": "com.v", "localizedDescription": "Injected with Pro",
           "versions": [{"version": "1", "date": "2026-01-02", "downloadURL": "https://example.com/pro.ipa"}]},
          {"name": "Variant", "bundleIdentifier": "com.v", "localizedDescription": "Injected with Premium",
           "versions": [{"version": "1", "date": "2026-01-01", "localizedDescription": "Own notes"}]},
          {"name": "Day", "bundleIdentifier": "com.d", "version": "morning", "versionDate": "2025-05-01T08:00:00Z"},
          {"name": "Day", "bundleIdentifier": "com.d", "version": "evening", "versionDate": "2025-05-01T18:00:00z"}
        ]}
        """)
        XCTAssertEqual(repo.apps.map(\.name), ["Reader", "Reader", "Old", "Variant", "Day"],
                       "apps without a bundle ID are never merged by name alone")
        XCTAssertEqual(repo.apps.map(\.developerName).prefix(2), ["One", "Two"])
        XCTAssertEqual(Set(repo.apps.map(\.id)).count, repo.apps.count)
        XCTAssertEqual(repo.apps[2].versions?.map(\.version), ["2.0", "1.0"], "undated builds go by version number")
        XCTAssertEqual(repo.apps[3].versions?.map(\.variant), ["Injected with Pro", "Injected with Premium"])
        XCTAssertEqual(repo.apps[3].versions?.map(\.localizedDescription), [nil, "Own notes"], "a build keeps its own notes")
        XCTAssertEqual(repo.apps[4].versions?.map(\.version), ["evening", "morning"], "lowercase z keeps the time")
    }

    func testDateOnlyShowsTheSourcesDay() throws {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        NSTimeZone.default = TimeZone(identifier: "America/Los_Angeles")!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let mayFirst = try XCTUnwrap(calendar.date(from: DateComponents(year: 2025, month: 5, day: 1, hour: 12)))
            .formatted(date: .abbreviated, time: .omitted)
        XCTAssertEqual(SourceDate.text("2025-05-01"), mayFirst, "not April 30 west of Greenwich")
        XCTAssertEqual(SourceDate.text("2025-05-01T20:00:00Z"), mayFirst, "a zoned time shows in the local day")
        XCTAssertNil(SourceDate.text("soon"))
    }

    func testDownloadCancelledBeforeStartingStillFinishes() {
        let finished = expectation(description: "download finished")
        Task {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await DownloadPolicy.data(for: URLRequest(url: URL(string: "https://example.invalid/source.json")!), limit: 1024)
                XCTFail("a cancelled download shouldn't succeed")
            } catch {}
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)
    }

    func testVisibilityEdgeCases() throws {
        let repo = try decode("""
        {"news": [{"title": "General"}, {"title": "Shared", "appID": "com.shared"}, {"title": "One", "appID": "com.one"}],
         "featuredApps": ["com.shared"],
         "apps": [
          {"name": "Y", "developerName": "First"},
          {"name": "Y", "developerName": "Second"},
          {"name": "Y", "developerName": "Third"},
          {"name": "", "bundleIdentifier": "com.intsig.CamScannerLite", "version": "1", "downloadURL": "https://example.com/c.ipa"},
          {"name": "Mixed", "bundleIdentifier": "com.m", "version": "1", "downloadURL": "https://example.com/legacy1.ipa",
           "versions": [{"version": "3"}, {"version": "2", "downloadURL": "https://example.com/2.ipa"}]},
          {"name": "Sized", "bundleIdentifier": "com.s", "versions": [
            {"version": "2", "size": "42", "downloadURL": "https://example.com/s2.ipa"},
            {"version": 1.5, "downloadURL": "https://example.com/s1.ipa"}]},
          {"name": "Widgy", "bundleIdentifier": "com.shared"},
          {"name": "Captions", "bundleIdentifier": "com.shared"},
          {"name": "Solo", "bundleIdentifier": "com.one"}
        ]}
        """)
        XCTAssertEqual(Set(repo.apps.map(\.id)).count, repo.apps.count, "identical apps without a bundle ID get their own ids")
        XCTAssertEqual(repo.apps[3].displayName, "com.intsig.CamScannerLite", "a blank name shows the bundle ID")

        let mixed = repo.apps[4]
        XCTAssertEqual(mixed.latestVersion, "2", "Get installs the first build with a download, and says so")
        XCTAssertEqual(mixed.latestDownloadURL?.lastPathComponent, "2.ipa")

        let sized = repo.apps[5]
        XCTAssertEqual(sized.versions?.count, 2, "an odd field doesn't drop a version or its app")
        XCTAssertEqual(sized.versions?.first?.size, 42)
        XCTAssertEqual(sized.versions?.last?.version, "1.5")

        XCTAssertNil(repo.app(forNews: repo.news[0]), "an item without an app opens its own link")
        XCTAssertNil(repo.app(forNews: repo.news[1]), "nor one whose ID names several apps")
        XCTAssertEqual(repo.app(forNews: repo.news[2])?.name, "Solo")
        XCTAssertEqual(repo.featured.map(\.name), ["Widgy", "Captions"], "a featured ID shared by two apps shows both")
    }

    func testRejectsImpossibleDates() {
        XCTAssertNil(SourceDate.parse("2025-02-31"))
        XCTAssertNil(SourceDate.parse("2023-02-29"))
        XCTAssertNotNil(SourceDate.parse("2024-02-29"))
        XCTAssertNil(SourceDate.parse("2025-05-01junk"), "a valid day followed by junk isn't a date")
        XCTAssertNil(SourceDate.parse("2025-05-01T25:00:00Z"))
        XCTAssertNil(SourceDate.parse("2025-05-01T12:00:00+0"))
        XCTAssertEqual(SourceDate.parse("2025-05-01T12:00"), SourceDate.parse("2025-05-01"), "no zone: the day")
        XCTAssertEqual(SourceDate.parse("2024-05-01 12:00:00 +0000"), SourceDate.parse("2024-05-01T12:00:00Z"))
    }

    func testLegacyDownloadSurvivesMerging() throws {
        let repo = try decode("""
        {"apps": [
          {"name": "App", "bundleIdentifier": "com.a", "version": "3", "downloadURL": "https://example.com/3.ipa",
           "versions": [{"version": "2"}]},
          {"name": "App", "bundleIdentifier": "com.a", "versions": [{"version": "1"}]}
        ]}
        """)
        let app = try XCTUnwrap(repo.apps.first)
        XCTAssertEqual(repo.apps.count, 1)
        XCTAssertEqual(app.latestDownloadURL?.lastPathComponent, "3.ipa", "the only download isn't lost")
        XCTAssertEqual(app.latestVersion, "3")
        XCTAssertEqual(SourceUpdates.newestBuild(of: app)?.url.lastPathComponent, "3.ipa")
    }

    func testReadsMarketingVersion() throws {
        let repo = try decode("""
        {"apps": [{"name": "RedditFilter", "bundleIdentifier": "com.reddit.Reddit", "versions": [
          {"version": "2026.46.0", "marketingVersion": "1.4.1 (Reddit 2026.46.0)", "downloadURL": "https://example.com/a.ipa"}]},
          {"name": "Plain", "bundleIdentifier": "com.p", "version": "2.0", "downloadURL": "https://example.com/p.ipa"}]}
        """)
        XCTAssertEqual(repo.apps[0].latestVersion, "2026.46.0", "updates still compare the version")
        XCTAssertEqual(repo.apps[0].latestLabel, "1.4.1 (Reddit 2026.46.0)", "but people see the marketing version")
        XCTAssertEqual(repo.apps[1].latestLabel, "2.0")
    }

    func testBlankNamedAppsStayApartByVariant() throws {
        let repo = try decode("""
        {"apps": [
          {"name": "", "bundleIdentifier": "com.intsig.CamScannerLite", "version": "7.30.6", "versionDate": "2026-11-30",
           "downloadURL": "https://example.com/vip2.ipa", "localizedDescription": "Injected with VIP"},
          {"name": "", "bundleIdentifier": "com.intsig.CamScannerLite", "version": "23.0", "versionDate": "2026-11-28",
           "downloadURL": "https://example.com/pro.ipa", "localizedDescription": "Injected with Pro"},
          {"name": "", "bundleIdentifier": "com.intsig.CamScannerLite", "version": "7.30.5", "versionDate": "2026-11-25",
           "downloadURL": "https://example.com/vip1.ipa", "localizedDescription": "Injected with VIP"},
          {"name": "Named", "bundleIdentifier": "com.n", "version": "2", "localizedDescription": "Injected with Pro"},
          {"name": "Named", "bundleIdentifier": "com.n", "version": "1", "localizedDescription": "Injected with VIP"}
        ]}
        """)
        XCTAssertEqual(repo.apps.count, 3, "blank names merge per variant; named apps still merge across variants")
        XCTAssertEqual(repo.apps[0].versions?.map(\.version), ["7.30.6", "7.30.5"])
        XCTAssertEqual(repo.apps[0].summary, "Injected with VIP")
        XCTAssertEqual(repo.apps[1].latestVersion, "23.0")
        XCTAssertEqual(Set(repo.apps.map(\.id)).count, 3)
    }

    func testNoticesADownloadThatIsAnotherApp() throws {
        let listing = try decode("""
        {"apps": [{"name": "", "bundleIdentifier": "com.intsig.CamScannerLite", "version": "4.4.2",
                   "downloadURL": "https://example.com/pro.ipa", "localizedDescription": "Injected with Pro"}]}
        """).apps[0]
        let origin = SourceOrigin(sourceID: UUID(), app: listing, build: listing.currentBuild)
        let url = URL(string: "https://example.com/pro.ipa")!
        var imported = LibraryApp(kind: .imported, name: "MDBlank", bundleID: "tech.miidii.MDBlank", version: "4.4.2",
                                  build: "1", appFolderName: "MDBlank.app", size: 0)
        let mismatch = try XCTUnwrap(SourceMismatch(app: imported, origin: origin, downloadURL: url))
        let report = mismatch.report(sourceName: "AppTesters IPA Repo", sourceURL: URL(string: "https://repository.apptesters.org/"))
        XCTAssertTrue(report.contains("com.intsig.CamScannerLite") && report.contains("tech.miidii.MDBlank") && report.contains("pro.ipa"))

        imported.bundleID = "com.intsig.CamScannerLite"
        XCTAssertNil(SourceMismatch(app: imported, origin: origin, downloadURL: url), "a matching bundle ID is fine")
        XCTAssertNil(SourceMismatch(app: imported, origin: nil, downloadURL: url), "not for downloads from outside sources")
    }

    func testWarnsAboutListingsThatLookWrong() throws {
        func app(_ name: String, _ builds: [(String, String)]) throws -> SourceApp {
            let entries = builds.map { #"{"name": "\#(name)", "bundleIdentifier": "com.x", "version": "\#($0.0)", "versionDate": "\#($0.1)"}"# }
            return try XCTUnwrap(decode(#"{"apps": [\#(entries.joined(separator: ","))]}"#).apps.first)
        }
        let mixed = try app("FaceLab", [("4.45.0", "2025-12-13"), ("2.88", "2026-03-27"), ("4.46.0", "2026-04-01"),
                                        ("2.90", "2026-04-10"), ("5.1.0", "2026-05-06"), ("2.91", "2026-05-28")])
        XCTAssertEqual(mixed.listingWarning, .mixedVersions)

        let steady = try app("Steady", [("1.0", "2026-01-01"), ("1.1", "2026-02-01"), ("2.0", "2026-03-01"),
                                        ("1.9.1", "2026-03-05"), ("2.1", "2026-04-01"), ("3.0", "2026-05-01")])
        XCTAssertNil(steady.listingWarning, "one hotfix for an older version isn't a warning")

        let unnamed = try app("", [("7.30.6", "2026-11-30")])
        XCTAssertEqual(unnamed.listingWarning, .unnamed)
        XCTAssertTrue(mixed.listingReport(sourceName: "Repo", sourceURL: nil).contains("2.91"))
    }
}
