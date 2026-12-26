import XCTest
@testable import Signet

final class GitHubReleasesTests: XCTestCase {
    /// Trimmed from a real `GET /repos/utmapp/UTM/releases` response.
    private let releasesJSON = #"""
    [
      {
        "id": 449734595, "tag_name": "v5.0.9-2", "name": "v5.0.9", "draft": false, "prerelease": false,
        "published_at": "2026-11-18T09:03:04Z", "html_url": "https://github.com/utmapp/UTM/releases/tag/v5.0.9-2",
        "body": "Notes", "author": {"login": "osy"},
        "assets": [
          {"id": 762893604, "name": "UTM-SE.ipa", "size": 237418770, "content_type": "application/octet-stream",
           "browser_download_url": "https://github.com/utmapp/UTM/releases/download/v5.0.9-2/UTM-SE.ipa"},
          {"id": 762916296, "name": "UTM.dmg", "size": 304699821, "content_type": "application/octet-stream",
           "browser_download_url": "https://github.com/utmapp/UTM/releases/download/v5.0.9-2/UTM.dmg"},
          {"id": 762886493, "name": "UTM.ipa", "size": 150730029, "content_type": "application/octet-stream",
           "browser_download_url": "https://github.com/utmapp/UTM/releases/download/v5.0.9-2/UTM.ipa"}
        ]
      },
      {
        "id": 447515343, "tag_name": "v5.0.9", "name": "v5.0.9", "draft": false, "prerelease": false,
        "published_at": "2026-11-16T19:46:15Z", "html_url": "https://github.com/utmapp/UTM/releases/tag/v5.0.9",
        "body": null,
        "assets": [
          {"id": 756409373, "name": "UTM.ipa", "size": 150730050, "content_type": "application/octet-stream",
           "browser_download_url": "https://github.com/utmapp/UTM/releases/download/v5.0.9/UTM.ipa"}
        ]
      },
      {"id": "malformed"}
    ]
    """#

    private func release(_ tag: String, daysAgo: Double, prerelease: Bool = false, assets: [String]) -> GitHubRelease {
        GitHubRelease(
            id: tag.hashValue, tagName: tag, name: nil, body: nil, draft: false, prerelease: prerelease,
            publishedAt: Date(timeIntervalSinceNow: -daysAgo * 86_400), htmlUrl: nil,
            assets: assets.enumerated().map { index, name in
                GitHubAsset(id: index, name: name, size: 1,
                            browserDownloadUrl: URL(string: "https://github.com/o/r/releases/download/\(tag)/\(name)")!)
            }
        )
    }

    func testParsesRepositoryInput() {
        let expected = ("utmapp", "UTM")
        for input in [
            "utmapp/UTM",
            " utmapp/UTM ",
            "github.com/utmapp/UTM",
            "https://github.com/utmapp/UTM",
            "https://github.com/utmapp/UTM.git",
            "https://github.com/utmapp/UTM/releases/latest",
            "https://www.github.com/utmapp/UTM?tab=readme",
            "git@github.com:utmapp/UTM.git",
        ] {
            let parsed = GitHub.parseRepository(input)
            XCTAssertEqual(parsed?.owner, expected.0, input)
            XCTAssertEqual(parsed?.name, expected.1, input)
        }
        XCTAssertNil(GitHub.parseRepository("utmapp"))
        XCTAssertNil(GitHub.parseRepository("https://gitlab.com/utmapp/UTM"))
        XCTAssertNil(GitHub.parseRepository("owner/re po"))
    }

    func testRecognizesReleaseDownloadURLs() {
        let parsed = GitHub.repository(ofDownloadURL: "https://github.com/utmapp/UTM/releases/download/v5.0.9/UTM.ipa")
        XCTAssertEqual(parsed?.owner, "utmapp")
        XCTAssertEqual(parsed?.name, "UTM")
        XCTAssertNil(GitHub.repository(ofDownloadURL: "https://github.com/utmapp/UTM/archive/v5.0.9.zip"))
        XCTAssertNil(GitHub.repository(ofDownloadURL: "https://example.com/utmapp/UTM/releases/download/v1/a.ipa"))
    }

    func testDecodesReleasesAndPicksTheChosenIPA() throws {
        let releases = try GitHub.decodeReleases(Data(releasesJSON.utf8))
        XCTAssertEqual(releases.map(\.tagName), ["v5.0.9-2", "v5.0.9"], "the malformed entry is skipped")
        XCTAssertEqual(releases[0].ipaAssets.map(\.name), ["UTM-SE.ipa", "UTM.ipa"])

        var repo = TrackedRepo(owner: "utmapp", name: "UTM")
        XCTAssertEqual(GitHub.latest(in: releases, for: repo)?.asset.name, "UTM-SE.ipa", "first IPA without a preference")

        repo.assetName = "utm.ipa"
        let latest = try XCTUnwrap(GitHub.latest(in: releases, for: repo))
        XCTAssertEqual(latest.release.tagName, "v5.0.9-2")
        XCTAssertEqual(latest.asset.browserDownloadUrl.absoluteString,
                       "https://github.com/utmapp/UTM/releases/download/v5.0.9-2/UTM.ipa")

        // A preference nothing matches must not fall back to a different app.
        repo.assetName = "UTM-Remote.ipa"
        XCTAssertNil(GitHub.latest(in: releases, for: repo))
    }

    func testMatchesAssetsRenamedEachVersion() {
        let releases = [
            release("v2.0", daysAgo: 1, assets: ["MyApp_v2.0.ipa", "MyApp-Lite_v2.0.ipa"]),
            release("v1.0", daysAgo: 9, assets: ["MyApp_v1.0.ipa"]),
        ]
        var repo = TrackedRepo(owner: "o", name: "r")
        repo.assetName = "MyApp_v1.0.ipa"
        XCTAssertEqual(GitHub.latest(in: releases, for: repo)?.asset.name, "MyApp_v2.0.ipa")
    }

    func testSkipsPrereleasesAndReleasesWithoutIPAs() {
        let releases = [
            release("v3.0-beta", daysAgo: 1, prerelease: true, assets: ["App.ipa"]),
            release("v2.1", daysAgo: 2, assets: ["App.dmg"]),
            release("v2.0", daysAgo: 5, assets: ["App.ipa"]),
        ]
        var repo = TrackedRepo(owner: "o", name: "r")
        XCTAssertEqual(GitHub.visibleReleases(releases, for: repo).map(\.tagName), ["v2.0"])
        XCTAssertEqual(GitHub.latest(in: releases, for: repo)?.release.tagName, "v2.0")

        repo.includePrereleases = true
        XCTAssertEqual(GitHub.latest(in: releases, for: repo)?.release.tagName, "v3.0-beta")
    }

    // MARK: - Two versions side by side

    /// Trimmed from NeoFreeBird/app, which publishes v6 and v7 within minutes of each other.
    private var parallelReleases: [GitHubRelease] {
        func assets(_ version: String) -> [String] {
            ["sideloaded-Twitter", "sideloaded-X", "trollstore-Twitter", "trollstore-X"].map {
                "NeoFreeBird-\($0)_\(version).\($0.hasPrefix("troll") ? "tipa" : "ipa")"
            }
        }
        return [
            release("v7.5.0", daysAgo: 9.001, assets: assets("7.5.0_12.53")),
            release("v6.12.0", daysAgo: 9, assets: assets("6.12.0_12.53")),
            release("v7.4.2", daysAgo: 16, assets: assets("7.4.2_12.51")),
            release("v6.11.1", daysAgo: 16.7, assets: assets("6.11.1_12.51")),
        ]
    }

    func testFollowsTheReleaseLabelledLatest() {
        let releases = parallelReleases
        let repo = TrackedRepo(owner: "o", name: "r")
        XCTAssertEqual(GitHub.latest(in: releases, for: repo, latestID: releases[0].id)?.release.tagName, "v7.5.0")
        XCTAssertEqual(GitHub.latest(in: releases, for: repo, latestID: releases[2].id)?.release.tagName, "v7.4.2",
                       "the project's own choice wins over a higher version")
        XCTAssertEqual(GitHub.latest(in: releases, for: repo)?.release.tagName, "v7.5.0", "highest version without a label")

        // The labelled release has no IPA yet: stay on v7 instead of moving to the later v6.
        let uploading = [release("v7.6.0", daysAgo: 0, assets: [])] + releases
        XCTAssertEqual(GitHub.latest(in: uploading, for: repo, latestID: uploading[0].id)?.release.tagName, "v7.5.0")
    }

    func testPrereleasesHaveToBeNewerThanTheLatest() {
        var repo = TrackedRepo(owner: "o", name: "r")
        repo.includePrereleases = true
        let stable = release("v7.5.0", daysAgo: 5, assets: ["App.ipa"])
        func latest(_ tag: String, daysAgo: Double) -> String? {
            let pre = release(tag, daysAgo: daysAgo, prerelease: true, assets: ["App.ipa"])
            return GitHub.latest(in: [stable, pre], for: repo, latestID: stable.id)?.release.tagName
        }
        XCTAssertEqual(latest("v7.6.0-beta", daysAgo: 1), "v7.6.0-beta")
        XCTAssertEqual(latest("nightly", daysAgo: 1), "nightly")
        XCTAssertEqual(latest("v7.5.0-beta", daysAgo: 9), "v7.5.0")
        XCTAssertEqual(latest("v6.13.0-beta", daysAgo: 1), "v7.5.0", "a beta of the older line isn't newer")
        XCTAssertEqual(latest("v6-rc1", daysAgo: 1), "v7.5.0")

        let candidates = [release("v6.12.0-rc", daysAgo: 1, prerelease: true, assets: ["App.ipa"]),
                          release("v7.5.0-rc", daysAgo: 2, prerelease: true, assets: ["App.ipa"])]
        XCTAssertEqual(GitHub.latest(in: candidates, for: repo)?.release.tagName, "v7.5.0-rc")
        let old = release("v5.0", daysAgo: 9, assets: ["App.ipa"])
        XCTAssertEqual(GitHub.latest(in: candidates + [old], for: repo, latestID: old.id)?.release.tagName, "v7.5.0-rc")
    }

    func testReadsVersionsFromTags() {
        XCTAssertEqual(GitHub.version(ofTag: "v5.0.9-2"), "5.0.9")
        XCTAssertEqual(GitHub.version(ofTag: "ios/v1.10"), "1.10")
        XCTAssertEqual(GitHub.version(ofTag: "v12"), "v12")
        XCTAssertEqual(GitHub.version(ofTag: "v6-rc1"), "v6")
        XCTAssertNil(GitHub.version(ofTag: "nightly-7"))

        // Switching from dates to version numbers: only the publish date says which is newer.
        let dated = release("2024.10", daysAgo: 9, assets: ["App.ipa"]), numbered = release("1.0", daysAgo: 1, assets: ["App.ipa"])
        XCTAssertNil(GitHub.compareVersions(dated, numbered))
        XCTAssertTrue(GitHub.isNewer(numbered, than: dated))
        XCTAssertEqual(GitHub.latest(in: [dated, numbered], for: TrackedRepo(owner: "o", name: "r"))?.release.tagName, "1.0")
    }

    func testNameFilterChoosesTheIPA() {
        let releases = parallelReleases
        var repo = TrackedRepo(owner: "o", name: "r")
        func latest(_ filter: String) -> String? {
            repo.assetFilter = filter
            return GitHub.latest(in: releases, for: repo, latestID: releases[0].id)?.asset.name
        }
        XCTAssertEqual(latest("sideloaded twitter"), "NeoFreeBird-sideloaded-Twitter_7.5.0_12.53.ipa")
        XCTAssertEqual(latest("X_ SIDELOADED"), "NeoFreeBird-sideloaded-X_7.5.0_12.53.ipa", "any order, any case")
        XCTAssertEqual(latest("sideloaded twitter_6."), "NeoFreeBird-sideloaded-Twitter_6.12.0_12.53.ipa", "stays on v6")
        XCTAssertEqual(latest("-sideloaded -twitter"), "NeoFreeBird-trollstore-X_7.5.0_12.53.tipa")
        XCTAssertEqual(latest("jailbreak, trollstore-x"), "NeoFreeBird-trollstore-X_7.5.0_12.53.tipa",
                       "the second option, and a hyphen inside a word isn't an exclusion")
        XCTAssertEqual(latest("twitter_6., x_7."), "NeoFreeBird-sideloaded-X_7.5.0_12.53.ipa",
                       "the latest release wins over an earlier option in an older one")
        XCTAssertNil(latest("jailbreak"), "never falls back to a different app")
        for empty in ["", "  ", " , ", "-"] {
            XCTAssertEqual(latest(empty), "NeoFreeBird-sideloaded-Twitter_7.5.0_12.53.ipa", "nothing to match: \(empty)")
        }
    }

    func testIgnoredReleasesDisappear() throws {
        let releases = parallelReleases
        var repo = TrackedRepo(owner: "o", name: "r")
        func latest(_ words: String, label: Int = 0) -> String? {
            repo.ignoredWords = words
            return GitHub.latest(in: releases, for: repo, latestID: releases[label].id)?.release.tagName
        }
        XCTAssertEqual(latest("v6", label: 1), "v7.5.0", "even when it's labelled Latest")
        XCTAssertEqual(latest("V7"), "v6.12.0", "ignores case")
        XCTAssertEqual(latest("beta, 7.5 6.12"), "v7.4.2", "any word, separated by commas or spaces")
        XCTAssertNil(latest("v6,v7"))
        for empty in ["", " , "] { XCTAssertEqual(latest(empty), "v7.5.0") }

        var titled = release("build-12", daysAgo: 0, assets: ["App.ipa"])
        titled.name = "Nightly Build"
        repo.ignoredWords = "nightly"
        XCTAssertTrue(GitHub.isIgnored(titled, by: repo), "titles count too")
        repo.includePrereleases = true
        titled.prerelease = true
        XCTAssertEqual(GitHub.latest(in: [titled] + releases, for: repo)?.release.tagName, "v7.5.0")

        repo.ignoredWords = "v6"
        XCTAssertEqual(GitHub.visibleReleases(releases, for: repo).map(\.tagName), ["v7.5.0", "v7.4.2"])
        XCTAssertEqual(try JSONDecoder().decode(TrackedRepo.self, from: JSONEncoder().encode(repo)), repo)
    }

    func testNameFilterDecidesWhichDownloadsBelongToTheRepo() throws {
        var repo = TrackedRepo(owner: "o", name: "r")
        repo.assetFilter = "twitter_6."
        XCTAssertTrue(GitHub.isDownload("https://github.com/o/r/releases/download/v6.12.0/App-Twitter_6.12.0.ipa", from: repo))
        XCTAssertFalse(GitHub.isDownload("https://github.com/o/r/releases/download/v7.5.0/App-Twitter_7.5.0.ipa", from: repo))
        XCTAssertFalse(GitHub.isDownload("https://github.com/o/other/releases/download/v6/App-Twitter_6.0.ipa", from: repo))
        XCTAssertEqual(try JSONDecoder().decode(TrackedRepo.self, from: JSONEncoder().encode(repo)), repo)
    }

    /// Runs a check against canned GitHub responses, then removes the repo.
    @MainActor
    private func withStore(_ body: (GitHubStore, TrackedRepo) async throws -> Void) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubStub.self]
        GitHubStub.reset()
        let github = GitHubStore(session: URLSession(configuration: configuration))
        let repo = TrackedRepo(owner: "o", name: "r")
        github.repos.filter { $0.fullName == repo.fullName }.forEach { github.delete($0.id) }
        github.restore([repo])
        defer { github.delete(repo.id) }
        try await body(github, repo)
    }

    private func json(_ id: Int, _ tag: String, _ date: String) -> String {
        """
        {"id": \(id), "tag_name": "\(tag)", "draft": false, "prerelease": false, "published_at": "\(date)", "assets": [
          {"id": \(id)0, "name": "App.ipa", "size": 1, "browser_download_url": "https://github.com/o/r/releases/download/\(tag)/App.ipa"}]}
        """
    }

    @MainActor
    func testChecksAskForTheLatestLabelOnlyWhenNeeded() async throws {
        let v7 = json(7, "v7.5.0", "2026-12-17T18:53:24Z"), v6 = json(6, "v6.12.0", "2026-12-17T18:54:31Z")
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(v6), \(v7)]")
            GitHubStub.latest = (200, v7)
            await github.refresh(repo, automatic: true)
            XCTAssertNil(github.errors[repo.id])
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v7.5.0")
            XCTAssertEqual(GitHubStub.latestRequests, 1)

            GitHubStub.list = (304, "")
            await github.refresh(repo, automatic: true)
            XCTAssertEqual(GitHubStub.latestRequests, 1, "nothing changed")
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v7.5.0")

            GitHubStub.latest = (200, v6)
            await github.refresh(repo)
            XCTAssertEqual(GitHubStub.latestRequests, 2, "refreshing by hand always asks")
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v6.12.0")
        }
    }

    @MainActor
    func testLatestLabelOutsideTheListOrMissing() async throws {
        let new = json(9, "v2.0", "2026-12-17T18:53:24Z"), old = json(1, "v1.0", "2026-01-01T00:00:00Z")
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(new)]")
            GitHubStub.latest = (200, old)
            await github.refresh(repo)
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v1.0", "older than the releases in the list")

            // A failed check keeps what was known instead of saving half of it.
            GitHubStub.list = (200, "[\(new), \(old)]")
            GitHubStub.latest = (500, "")
            await github.refresh(repo)
            XCTAssertNotNil(github.errors[repo.id])
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v1.0")

            // Only pre-releases: GitHub answers 404, which isn't an error.
            GitHubStub.list = (200, "[\(new.replacingOccurrences(of: #""prerelease": false"#, with: #""prerelease": true"#))]")
            GitHubStub.latest = (404, "")
            await github.refresh(repo)
            XCTAssertNil(github.latest(for: repo))
            var including = repo
            including.includePrereleases = true
            github.update(including)
            XCTAssertNil(github.errors[repo.id])
            XCTAssertEqual(github.caches[repo.id]?.latestID, 0)
            XCTAssertEqual(github.latest(for: including)?.release.tagName, "v2.0")
        }
    }

    @MainActor
    func testUpdatesNeverGoBackwards() async throws {
        let v7 = json(7, "v7.5.0", "2026-12-17T18:53:24Z"), v6 = json(6, "v6.12.0", "2026-12-17T18:54:31Z")
        let beta = json(8, "v7.6.0", "2026-12-20T00:00:00Z").replacingOccurrences(of: #""prerelease": false"#, with: #""prerelease": true"#)
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(beta), \(v6), \(v7)]")
            GitHubStub.latest = (200, v7)
            await github.refresh(repo)
            let library = LibraryStore()
            @MainActor func status(afterDownloading tag: String) throws -> GitHub.UpdateState {
                var current = try XCTUnwrap(github.repo(repo.id))
                current.lastDownloadedURL = URL(string: "https://github.com/o/r/releases/download/\(tag)/App.ipa")
                return github.status(of: current, in: library)
            }
            XCTAssertEqual(try status(afterDownloading: "v7.5.0"), .upToDate)
            XCTAssertEqual(try status(afterDownloading: "v6.12.0"), .updateAvailable)
            XCTAssertEqual(try status(afterDownloading: "v7.6.0"), .upToDate, "a pre-release downloaded by hand is newer")

            // Ignoring a version you have: moving down isn't an update, moving up is.
            @MainActor func status(ignoring words: String, afterDownloading tag: String) throws -> GitHub.UpdateState {
                var current = try XCTUnwrap(github.repo(repo.id))
                current.ignoredWords = words
                current.lastDownloadedURL = URL(string: "https://github.com/o/r/releases/download/\(tag)/App.ipa")
                return github.status(of: current, in: library)
            }
            XCTAssertEqual(try status(ignoring: "v7", afterDownloading: "v7.5.0"), .notDownloaded)
            XCTAssertEqual(try status(ignoring: "v7", afterDownloading: "v6.12.0"), .upToDate)
            XCTAssertEqual(try status(ignoring: "v6", afterDownloading: "v6.12.0"), .updateAvailable)

            // The last download was a different IPA, so there's nothing to update yet.
            var current = try XCTUnwrap(github.repo(repo.id))
            current.lastDownloadedURL = URL(string: "https://github.com/o/r/releases/download/v7.5.0/Other.ipa")
            current.assetFilter = "app"
            XCTAssertEqual(github.status(of: current, in: library), .notDownloaded)
        }
    }

    private func app(_ url: String, version: String) -> LibraryApp {
        var app = LibraryApp(kind: .imported, name: "App", bundleID: "com.test", version: version, build: "1", appFolderName: "A.app", size: 0)
        app.sourceURL = url
        return app
    }

    private func url(_ tag: String, _ file: String = "App.ipa", repo: String = "o/r") -> String {
        "https://github.com/\(repo)/releases/download/\(tag)/\(file)"
    }

    @MainActor
    func testHigherVersionsBlockDowngrades() async throws {
        let v6 = json(6, "v6.12.0", "2026-12-18T00:00:00Z"), v7 = json(7, "v7.5.0", "2026-12-17T00:00:00Z")
        try await withStore { github, repo in
            var auto = repo
            auto.autoDownload = true
            github.update(auto)
            // v7.5.0 isn't in the list any more, then it is but v6 is labelled Latest.
            for list in ["[\(v6)]", "[\(v6), \(v7)]"] {
                GitHubStub.list = (200, list)
                GitHubStub.latest = (200, v6)
                await github.refresh(auto)
                XCTAssertEqual(github.latest(for: auto)?.release.tagName, "v6.12.0")
                XCTAssertNotNil(github.nextAutoDownload(repo.id, apps: []), "nothing downloaded yet")

                let seven = app(url("v7.5.0"), version: "7.5.0"), five = app(url("v5.0"), version: "5.0")
                XCTAssertEqual(github.status(of: auto, apps: [seven]), .upToDate)
                XCTAssertNil(github.nextAutoDownload(repo.id, apps: [seven]))
                XCTAssertEqual(github.status(of: auto, apps: [five]), .updateAvailable)
                XCTAssertNotNil(github.nextAutoDownload(repo.id, apps: [five]))

                // With v7 ignored, the update is for the v5 copy.
                var ignoring = auto
                ignoring.ignoredWords = "v7"
                github.update(ignoring)
                XCTAssertEqual(github.status(of: ignoring, apps: [seven]), .notDownloaded)
                XCTAssertEqual(github.updates(apps: [seven, five]).first { $0.id == repo.id }?.local?.version, "5.0")
                github.update(auto)
            }

            github.editingFiltersID = repo.id
            XCTAssertNil(github.nextAutoDownload(repo.id, apps: []), "held while a filter is being typed")
        }
    }

    @MainActor
    func testFailedChecksDontDownload() async throws {
        let v6 = json(6, "v6.12.0", "2026-12-18T00:00:00Z"), v7 = json(7, "v7.5.0", "2026-12-17T00:00:00Z")
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(v6)]")
            GitHubStub.latest = (200, v6)
            await github.refresh(repo)
            var auto = repo
            auto.autoDownload = true
            github.update(auto)
            GitHubStub.list = (200, "[\(v6), \(v7)]")
            GitHubStub.latest = (500, "")
            let library = LibraryStore()
            await github.refresh(auto, library: library)
            XCTAssertNotNil(github.errors[repo.id])
            XCTAssertNotNil(github.nextAutoDownload(repo.id, apps: []), "the old data alone would start one")
            XCTAssertTrue(library.downloads.isEmpty)
        }
    }

    @MainActor
    func testOnlyTheIPAAFilterPicksBelongsToTheRepo() async throws {
        func assets(_ tag: String, _ names: [String]) -> String {
            names.enumerated().map { #"{"id": \#($0.offset), "name": "\#($0.element)", "size": 1, "browser_download_url": "\#(url(tag, $0.element))"}"# }
                .joined(separator: ",")
        }
        func json(_ id: Int, _ tag: String, _ names: [String]) -> String {
            #"{"id": \#(id), "tag_name": "\#(tag)", "draft": false, "prerelease": false, "published_at": "2026-12-0\#(id)T00:00:00Z", "assets": [\#(assets(tag, names))]}"#
        }
        let two = json(2, "v2.0", ["Lite.ipa", "Pro.ipa"]), one = json(1, "v1.0", ["Lite.ipa"])
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(two), \(one)]")
            GitHubStub.latest = (200, two)
            await github.refresh(repo)
            var filtered = repo
            filtered.assetFilter = "pro, lite"
            github.update(filtered)
            XCTAssertEqual(github.latest(for: filtered)?.asset.name, "Pro.ipa")
            XCTAssertNotNil(github.repo(for: app(url("v2.0", "Pro.ipa"), version: "2")))
            XCTAssertNil(github.repo(for: app(url("v2.0", "Lite.ipa"), version: "2")), "Pro was the one picked from v2.0")
            XCTAssertNotNil(github.repo(for: app(url("v1.0", "Lite.ipa"), version: "1")), "the only choice in v1.0")
            XCTAssertNotNil(github.repo(for: app(url("v0.9", "Lite.ipa"), version: "1")), "too old to know")
        }
    }

    @MainActor
    func testRefreshedLatestReleaseReplacesTheOldCopy() async throws {
        let v6 = json(6, "v6.0", "2026-12-18T00:00:00Z"), v7 = json(7, "v7.0", "2026-01-01T00:00:00Z")
        let uploading = #"{"id": 7, "tag_name": "v7.0", "draft": false, "prerelease": false, "published_at": "2026-01-01T00:00:00Z", "assets": []}"#
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(v6)]")
            GitHubStub.latest = (200, uploading)
            await github.refresh(repo)
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v6.0")
            GitHubStub.list = (304, "")
            GitHubStub.latest = (200, v7)
            await github.refresh(repo)
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v7.0", "its IPA was uploaded since")
            GitHubStub.latest = (200, v6)
            await github.refresh(repo)
            XCTAssertEqual(github.releases(for: repo).map(\.tagName), ["v6.0"], "the old label's release is gone again")
        }
    }

    @MainActor
    func testFailedOldDownloadsKeepTheMarker() async throws {
        let v6 = json(6, "v6.0", "2026-12-18T00:00:00Z"), v7 = json(7, "v7.0", "2026-12-17T00:00:00Z")
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(v6), \(v7)]")
            GitHubStub.latest = (200, v7)
            await github.refresh(repo)
            for release in github.releases(for: repo).sorted(by: { $0.id > $1.id }) {
                github.markFailed(release.assets[0], repoID: repo.id)
            }
            XCTAssertEqual(github.repo(repo.id)?.failedDownloadURL?.absoluteString, url("v7.0"))
        }
    }

    @MainActor
    func testRenamedReposKeepTheirDownloads() async throws {
        let renamed = json(7, "v7.5.0", "2026-12-17T00:00:00Z").replacingOccurrences(of: "o/r/", with: "o/new/")
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(renamed)]")
            GitHubStub.latest = (200, renamed)
            await github.refresh(repo)
            XCTAssertEqual(github.status(of: repo, apps: [app(url("v7.5.0"), version: "7.5.0")]), .upToDate)
            XCTAssertEqual(github.status(of: repo, apps: [app(url("v7.0"), version: "7.0")]), .updateAvailable)
            XCTAssertNotNil(github.repo(for: app(url("v7.5.0", repo: "o/new"), version: "7.5.0")))
            XCTAssertNil(github.repo(for: app(url("v7.5.0", repo: "o/other"), version: "7.5.0")))
        }
    }

    @MainActor
    func testManualRefreshDuringACheckAsksForTheLabel() async throws {
        let v6 = json(6, "v6.0", "2026-12-18T00:00:00Z"), v7 = json(7, "v7.0", "2026-12-17T00:00:00Z")
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(v6), \(v7)]")
            GitHubStub.latest = (200, v6)
            await github.refresh(repo)
            GitHubStub.list = (304, "")
            GitHubStub.latest = (200, v7)
            GitHubStub.delay = 0.3
            let check = Task { await github.refresh(repo, automatic: true) }
            while !github.loading.contains(repo.id) { await Task.yield() }
            await github.refresh(repo)
            await check.value
            XCTAssertEqual(github.latest(for: repo)?.release.tagName, "v7.0")

            // A repo deleted during a check doesn't come back.
            let last = Task { await github.refresh(repo) }
            while !github.loading.contains(repo.id) { await Task.yield() }
            github.delete(repo.id)
            await last.value
            XCTAssertNil(github.caches[repo.id])
            XCTAssertNil(github.errors[repo.id])
        }
    }

    @MainActor
    func testCachesFromEarlierVersionsAskForTheLabel() async throws {
        let v6 = json(6, "v6.12.0", "2026-12-18T00:00:00Z"), v7 = json(7, "v7.5.0", "2026-12-17T00:00:00Z")
        let old = #"{"releases": [], "etag": "x", "checkedAt": 0}"#
        let cache = try JSONDecoder().decode(GitHubReleaseCache.self, from: Data(old.utf8))
        XCTAssertNil(cache.latestID)
        try await withStore { github, repo in
            GitHubStub.list = (200, "[\(v6), \(v7)]")
            GitHubStub.latest = (200, v7)
            var auto = repo
            auto.autoDownload = true
            github.update(auto)
            XCTAssertNil(github.nextAutoDownload(repo.id, apps: []), "never before the label is known")
            await github.refresh(auto, automatic: true)
            XCTAssertEqual(github.nextAutoDownload(repo.id, apps: [])?.release.tagName, "v7.5.0")
        }
    }

    func testSigningDefaultsOnlyApplyToTheFollowedIPA() {
        var repo = TrackedRepo(owner: "utmapp", name: "UTM")
        let utm = "https://github.com/utmapp/UTM/releases/download/v5.0.9/UTM.ipa"
        let se = "https://github.com/utmapp/UTM/releases/download/v5.0.9/UTM-SE.ipa"
        XCTAssertTrue(GitHub.isDownload(utm, from: repo))
        XCTAssertTrue(GitHub.isDownload(se, from: repo), "every IPA counts until one is chosen")
        XCTAssertTrue(GitHub.isDownload("https://GITHUB.com/UTMapp/utm/releases/download/v1/UTM.ipa", from: repo))
        XCTAssertFalse(GitHub.isDownload("https://github.com/other/UTM/releases/download/v1/UTM.ipa", from: repo))

        repo.assetName = "UTM.ipa"
        XCTAssertTrue(GitHub.isDownload(utm, from: repo))
        XCTAssertFalse(GitHub.isDownload(se, from: repo))
    }

    func testUpdateStateRemembersDownloadsThatLeftTheLibrary() {
        let old = URL(string: "https://github.com/o/r/releases/download/v1/App.ipa")!
        let new = URL(string: "https://github.com/o/r/releases/download/v2/App.ipa")!

        XCTAssertEqual(GitHub.updateState(latest: nil, lastDownloaded: old, inLibrary: false, hasOlderInLibrary: true), .noIPA)
        XCTAssertEqual(GitHub.updateState(latest: new, lastDownloaded: nil, inLibrary: false, hasOlderInLibrary: false), .notDownloaded)
        XCTAssertEqual(GitHub.updateState(latest: new, lastDownloaded: nil, inLibrary: false, hasOlderInLibrary: true), .updateAvailable)
        XCTAssertEqual(GitHub.updateState(latest: new, lastDownloaded: nil, inLibrary: true, hasOlderInLibrary: true), .upToDate)
        // The old IPA was deleted after installing: the new release is still an update.
        XCTAssertEqual(GitHub.updateState(latest: new, lastDownloaded: old, inLibrary: false, hasOlderInLibrary: false), .updateAvailable)
        // The new IPA was downloaded, then deleted: nothing new.
        XCTAssertEqual(GitHub.updateState(latest: new, lastDownloaded: new, inLibrary: false, hasOlderInLibrary: false), .upToDate)
    }

    @MainActor
    func testDownloadingAnUpdateDoesNotCountAsImported() throws {
        let asset = try XCTUnwrap(release("v2", daysAgo: 0, assets: ["App.ipa"]).assets.first)
        let library = LibraryStore()
        let github = GitHubStore()
        let download = LibraryStore.Download(url: asset.browserDownloadUrl, name: asset.name)
        library.downloads.append(download)
        XCTAssertFalse(github.isInLibrary(asset, library: library))
        download.phase = .importing
        XCTAssertFalse(github.isInLibrary(asset, library: library))
    }

    func testAutoDownloadFetchesEachReleaseOnce() {
        let old = URL(string: "https://github.com/o/r/releases/download/v1/App.ipa")!
        let new = URL(string: "https://github.com/o/r/releases/download/v2/App.ipa")!
        var repo = TrackedRepo(owner: "o", name: "r")
        XCTAssertFalse(GitHub.shouldAutoDownload(repo, latest: new, inLibrary: false), "off by default")

        repo.autoDownload = true
        XCTAssertTrue(GitHub.shouldAutoDownload(repo, latest: new, inLibrary: false))
        XCTAssertFalse(GitHub.shouldAutoDownload(repo, latest: new, inLibrary: true))
        XCTAssertFalse(GitHub.shouldAutoDownload(repo, latest: nil, inLibrary: false))

        repo.lastDownloadedURL = new // downloaded, then deleted or failed
        XCTAssertFalse(GitHub.shouldAutoDownload(repo, latest: new, inLibrary: false))
        repo.lastDownloadedURL = old
        XCTAssertTrue(GitHub.shouldAutoDownload(repo, latest: new, inLibrary: false))
        // A failed download isn't retried automatically; a newer release is.
        repo.failedDownloadURL = new
        XCTAssertFalse(GitHub.shouldAutoDownload(repo, latest: new, inLibrary: false))
        let newer = URL(string: "https://github.com/o/r/releases/download/v3/App.ipa")!
        XCTAssertTrue(GitHub.shouldAutoDownload(repo, latest: newer, inLibrary: false))
    }

    func testReleaseCacheRoundTripsThroughDefaultCoders() throws {
        let releases = try GitHub.decodeReleases(Data(releasesJSON.utf8))
        let caches = [UUID(): GitHubReleaseCache(releases: releases, etag: #"W/"abc""#, checkedAt: Date())]
        let decoded = try JSONDecoder().decode([UUID: GitHubReleaseCache].self, from: JSONEncoder().encode(caches))
        XCTAssertEqual(decoded.keys.first, caches.keys.first)
        XCTAssertEqual(decoded.values.first?.releases, releases)
        XCTAssertEqual(decoded.values.first?.etag, #"W/"abc""#)
    }

    func testGenericRepoNamesDisplayTheOwner() {
        XCTAssertEqual(TrackedRepo(owner: "NeoFreeBird", name: "app").displayName, "NeoFreeBird")
        XCTAssertEqual(TrackedRepo(owner: "acme", name: "iOS").displayName, "acme")
        XCTAssertEqual(TrackedRepo(owner: "utmapp", name: "UTM").displayName, "UTM")
    }

    func testTrackedRepoDecodesWithMissingOptionalFields() throws {
        let id = UUID()
        let json = #"{"id": "\#(id.uuidString)", "owner": "o", "name": "r"}"#
        let repo = try JSONDecoder().decode(TrackedRepo.self, from: Data(json.utf8))
        XCTAssertEqual(repo.id, id)
        XCTAssertFalse(repo.autoDownload)
        XCTAssertFalse(repo.includePrereleases)
        XCTAssertNil(repo.defaultBundleID)

        var edited = repo
        edited.bundleID = "  com.example.app "
        edited.certificateID = UUID()
        let roundTripped = try JSONDecoder().decode(TrackedRepo.self, from: JSONEncoder().encode(edited))
        XCTAssertEqual(roundTripped, edited)
        XCTAssertEqual(roundTripped.defaultBundleID, "com.example.app")
    }
}

/// Answers the two release requests with whatever the test sets.
private final class GitHubStub: URLProtocol {
    nonisolated(unsafe) static var list = (200, "[]")
    nonisolated(unsafe) static var latest = (404, "")
    nonisolated(unsafe) static var latestRequests = 0
    nonisolated(unsafe) static var delay: TimeInterval = 0

    static func reset() { (list, latest, latestRequests, delay) = ((200, "[]"), (404, ""), 0, 0) }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        if Self.delay > 0 { Thread.sleep(forTimeInterval: Self.delay) }
        let isLatest = request.url!.path.hasSuffix("/releases/latest")
        if isLatest { Self.latestRequests += 1 }
        let (status, body) = isLatest ? Self.latest : Self.list
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["ETag": "\"stub\""])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
