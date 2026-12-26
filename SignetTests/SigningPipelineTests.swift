import CryptoKit
import XCTest
import ZIPFoundation
@testable import Signet
import Zsign

/// End-to-end tests against fixtures from scripts/make-test-fixtures.sh.
final class SigningPipelineTests: XCTestCase {
    private func signedEntitlements(at executable: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: executable)
        func word(_ offset: Int, bigEndian: Bool = false) throws -> UInt32 {
            guard offset >= 0, offset + 4 <= data.count else { throw AppError("Invalid code signature") }
            let bytes = data[offset..<(offset + 4)]
            return bytes.reduce(UInt32(0)) { result, byte in
                bigEndian ? (result << 8) | UInt32(byte) : (result >> 8) | (UInt32(byte) << 24)
            }
        }
        XCTAssertEqual(try word(0), 0xfeedfacf)
        let commands = Int(try word(16))
        var offset = 32
        for _ in 0..<commands {
            let command = try word(offset)
            let length = Int(try word(offset + 4))
            guard length >= 8 else { throw AppError("Invalid load command") }
            if command == 0x1d {
                let signature = Int(try word(offset + 8))
                let count = Int(try word(signature + 8, bigEndian: true))
                for index in 0..<count {
                    let entry = signature + 12 + index * 8
                    if try word(entry, bigEndian: true) == 5 {
                        let blob = signature + Int(try word(entry + 4, bigEndian: true))
                        let blobLength = Int(try word(blob + 4, bigEndian: true))
                        guard blobLength >= 8, blob + blobLength <= data.count else { throw AppError("Invalid entitlements") }
                        return try XCTUnwrap(PropertyListSerialization.propertyList(
                            from: data.subdata(in: (blob + 8)..<(blob + blobLength)), format: nil) as? [String: Any])
                    }
                }
            }
            offset += length
        }
        throw AppError("No signed entitlements found")
    }

    private func fixture(_ name: String) throws -> URL {
        let folder = Bundle(for: Self.self).url(forResource: "Fixtures", withExtension: nil)
        guard let url = folder?.appendingPathComponent(name), FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("Missing fixture \(name). Run scripts/make-test-fixtures.sh first.")
        }
        return url
    }

    override func setUp() {
        Paths.prepare()
        CryptoSetup.loadProviders()
    }

    func testImportReadsBundleInfoAndIcon() throws {
        let app = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        defer { try? FileManager.default.removeItem(at: app.directory) }

        XCTAssertEqual(app.name, "Fixture App")
        XCTAssertEqual(app.bundleID, "com.example.fixture")
        XCTAssertEqual(app.version, "1.2.3")
        XCTAssertEqual(app.build, "42")
        XCTAssertEqual(app.appFolderName, "Fixture.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: app.iconURL.path), "icon should be extracted")
    }

    func testCertificateImportParsesProfile() throws {
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer { try? FileManager.default.removeItem(at: cert.directory); Keychain.delete(cert.id.uuidString) }

        XCTAssertEqual(cert.nickname, "Fixture Wildcard")
        XCTAssertEqual(cert.teamID, "TESTTEAM01")
        XCTAssertEqual(cert.bundleIDPattern, "*")
        XCTAssertTrue(cert.isWildcard)
        XCTAssertEqual(cert.provisionedDeviceCount, 1)
        XCTAssertEqual(cert.distributionKind, "Development")
        XCTAssertEqual(cert.entitlements["get-task-allow"], "true")
        XCTAssertEqual(cert.password, "fixture")
        if let matches = cert.certificateMatchesProfile { XCTAssertTrue(matches) }
    }

    func testKnownCertificateProfileMismatchStopsBeforeSigning() async throws {
        let app = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        defer { try? FileManager.default.removeItem(at: app.directory) }
        var cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer { try? FileManager.default.removeItem(at: cert.directory); Keychain.delete(cert.id.uuidString) }
        cert.certificateMatchesProfile = false
        // A stale flag alone doesn't block signing: the files are re-checked. Make them really mismatch by giving the
        // stored profile a different developer certificate.
        let profileData = try Data(contentsOf: cert.profileURL)
        let start = try XCTUnwrap(profileData.range(of: Data("<?xml".utf8)))
        let end = try XCTUnwrap(profileData.range(of: Data("</plist>".utf8)))
        var plist = try XCTUnwrap(PropertyListSerialization.propertyList(
            from: profileData.subdata(in: start.lowerBound..<end.upperBound), format: nil) as? [String: Any])
        plist["DeveloperCertificates"] = [Data([1, 2, 3])]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: cert.profileURL)
        do {
            _ = try await Signer.shared.sign(app, with: cert, options: SigningOptions(), log: { _ in })
            XCTFail("A known mismatch must be rejected")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("isn't included"), error.localizedDescription)
        }
    }

    func testStaleMismatchFlagIsRecheckedAgainstTheFiles() async throws {
        let app = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        defer { try? FileManager.default.removeItem(at: app.directory) }
        var cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer { try? FileManager.default.removeItem(at: cert.directory); Keychain.delete(cert.id.uuidString) }
        let fresh = CertificateImporter.certificateMatches(p12: cert.p12URL, password: "fixture",
                                                           profile: try ProvisioningProfile(url: cert.profileURL))
        guard fresh == true else { throw XCTSkip("Security.framework can't read the fixture p12 here") }
        // e.g. restored verbatim by 1.1: the pair matches, but the saved flag says it doesn't. Signing must go ahead.
        cert.certificateMatchesProfile = false
        let signed = try await Signer.shared.sign(app, with: cert, options: SigningOptions(), log: { _ in })
        defer { try? FileManager.default.removeItem(at: signed.directory) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: signed.ipaURL.path))
    }

    func testWrongPasswordIsRejected() throws {
        XCTAssertThrowsError(try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "nope", nickname: ""))
    }

    func testBundleIDMatching() {
        var cert = CertificateRecord(
            nickname: "", certificateName: "", teamName: "", teamID: "T", profileName: "",
            applicationIdentifier: "T.com.example.*", creationDate: Date(), expirationDate: Date(),
            provisionsAllDevices: false, entitlements: [:])
        XCTAssertTrue(cert.allows(bundleID: "com.example.app"))
        XCTAssertFalse(cert.allows(bundleID: "org.other.app"))
        XCTAssertFalse(cert.allows(bundleID: "com.example."))
        XCTAssertEqual(cert.suggestedBundleID(for: "org.other.app"), "com.example.org.other.app")
        XCTAssertNil(cert.suggestedBundleID(for: "com.example.app"))
        cert.applicationIdentifier = "T.com.example.app"
        XCTAssertTrue(cert.allows(bundleID: "com.example.app"))
        XCTAssertFalse(cert.allows(bundleID: "com.example.app2"))
        XCTAssertNil(cert.suggestedBundleID(for: "org.other.app"), "exact App IDs keep the app's own ID")
        XCTAssertNil(cert.bundleIDRequirement(for: "org.other.app"))
        cert.applicationIdentifier = "T.*"
        XCTAssertNil(cert.suggestedBundleID(for: "org.other.app"))
        XCTAssertNil(cert.bundleIDRequirement(for: "org.other.app"))
        cert.applicationIdentifier = "T.com.example.*"
        XCTAssertEqual(cert.bundleIDRequirement(for: "org.other.app"), "Must start with com.example.")
    }

    func testAppIDPrefixThatIsntTheTeamIDIsStripped() {
        var cert = CertificateRecord(
            nickname: "", certificateName: "", teamName: "", teamID: "TEAM000001", profileName: "",
            applicationIdentifier: "LEGACY0001.app.example.thing", creationDate: Date(), expirationDate: Date(),
            provisionsAllDevices: false, entitlements: [:])
        XCTAssertEqual(cert.bundleIDPattern, "app.example.thing")
        cert.applicationIdentifier = "TEAM000001.*"
        XCTAssertEqual(cert.bundleIDPattern, "*")
    }

    func testDamagedMainExecutableFailsInsteadOfSucceeding() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test-prefixed.mobileprovision"), password: "fixture", nickname: "Test")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        try Data("not a mach-o".utf8).write(to: source.appURL.appendingPathComponent("Fixture"))

        do {
            let signed = try await Signer.shared.sign(source, with: cert, options: SigningOptions()) { _ in }
            try? fm.removeItem(at: signed.directory)
            XCTFail("signing a damaged executable must fail")
        } catch {}
    }

    func testExtensionsGetTheSigningProfile() throws {
        let fm = FileManager.default
        let app = try Paths.newTempDirectory().appendingPathComponent("Host.app", isDirectory: true)
        defer { Paths.removeIfTemporary(app.deletingLastPathComponent()) }
        let appex = app.appendingPathComponent("PlugIns/Share.appex", isDirectory: true)
        try fm.createDirectory(at: appex, withIntermediateDirectories: true)
        try Data("app profile".utf8).write(to: app.appendingPathComponent("embedded.mobileprovision"))
        try Data("original developer".utf8).write(to: appex.appendingPathComponent("embedded.mobileprovision"))
        let ours = app.deletingLastPathComponent().appendingPathComponent("ours.mobileprovision")
        try Data("ours".utf8).write(to: ours)

        try Signer.replaceNestedProfiles(in: app, with: ours, remove: false)
        XCTAssertEqual(try Data(contentsOf: appex.appendingPathComponent("embedded.mobileprovision")), Data("ours".utf8))
        XCTAssertEqual(try Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision")), Data("app profile".utf8),
                       "the app's own profile is left to zsign")

        try Signer.replaceNestedProfiles(in: app, with: ours, remove: true)
        XCTAssertFalse(fm.fileExists(atPath: appex.appendingPathComponent("embedded.mobileprovision").path))
    }

    func testSignProducesPatchedSignedIPA() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test-prefixed.mobileprovision"), password: "fixture", nickname: "Test")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }

        var options = SigningOptions()
        options.appName = "Renamed"
        options.bundleID = "com.example.renamed"
        options.version = "9.9"
        options.enableFileSharing = true
        options.removeURLSchemes = true
        options.removeSupportedDevices = true
        options.customIcon = UIImage(contentsOfFile: source.iconURL.path)?.pngData()

        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }

        XCTAssertEqual(signed.kind, .signed)
        XCTAssertEqual(signed.name, "Renamed")
        XCTAssertEqual(signed.bundleID, "com.example.renamed")
        XCTAssertEqual(signed.version, "9.9")
        XCTAssertEqual(signed.originalAppID, source.id)
        XCTAssertTrue(fm.fileExists(atPath: signed.ipaURL.path))
        XCTAssertFalse(fm.fileExists(atPath: signed.payloadURL.path), "extracted payload is removed after zipping")

        // Unpack and inspect the result.
        let out = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: out) }
        try fm.unzipItem(at: signed.ipaURL, to: out)
        let app = out.appendingPathComponent("Payload/Fixture.app")
        let plist = try XCTUnwrap(NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")) as? [String: Any])
        XCTAssertEqual(plist["CFBundleIdentifier"] as? String, "com.example.renamed")
        XCTAssertEqual(plist["CFBundleDisplayName"] as? String, "Renamed")
        XCTAssertEqual(plist["UIFileSharingEnabled"] as? Bool, true)
        XCTAssertNil(plist["UISupportedDevices"])
        XCTAssertNil(plist["CFBundleURLTypes"])
        XCTAssertTrue(fm.fileExists(atPath: app.appendingPathComponent("SignerIcon60x60@2x.png").path))
        XCTAssertTrue(fm.fileExists(atPath: app.appendingPathComponent("_CodeSignature/CodeResources").path))
        XCTAssertTrue(fm.fileExists(atPath: app.appendingPathComponent("embedded.mobileprovision").path))
        XCTAssertTrue(Zsign.checkSigned(appExecutable: app.appendingPathComponent("Fixture").path))
        XCTAssertTrue(Zsign.checkSigned(appExecutable: app.appendingPathComponent("Frameworks/Helper.framework/Helper").path),
                      "read-only framework binaries are signed too")
        let entitlements = try signedEntitlements(at: app.appendingPathComponent("Fixture"))
        XCTAssertEqual(entitlements["application-identifier"] as? String, "TESTTEAM01.com.example.renamed")
        XCTAssertEqual(entitlements["keychain-access-groups"] as? [String], ["TESTTEAM01.com.example.renamed"])
        // Original stays untouched.
        XCTAssertEqual(try BundleInfo(appURL: source.appURL).bundleID, "com.example.fixture")
    }

    func testExactProfileKeepsTheAppsBundleIDUnlessAnotherIsChosen() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test-exact.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }

        var options = SigningOptions()
        options.bundleID = ""
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }

        // By default the app keeps its own ID, so it installs alongside other apps signed with this profile.
        XCTAssertEqual(signed.bundleID, "com.example.fixture")
        let app = try unpack(signed)
        XCTAssertEqual(try plistBundleID(app), "com.example.fixture")
        XCTAssertEqual(try signedEntitlements(at: app.appendingPathComponent("Fixture"))["application-identifier"] as? String,
                       "TESTTEAM01.com.example.exact")

        // A chosen bundle ID is applied as is.
        options.bundleID = "com.example.exact"
        let matched = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: matched.directory) }
        XCTAssertEqual(matched.bundleID, "com.example.exact")
        XCTAssertEqual(try plistBundleID(unpack(matched)), "com.example.exact")
    }

    private func unpack(_ signed: LibraryApp) throws -> URL {
        let out = try Paths.newTempDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: out) }
        try FileManager.default.unzipItem(at: signed.ipaURL, to: out)
        return out.appendingPathComponent("Payload/Fixture.app")
    }

    private func plistBundleID(_ app: URL) throws -> String? {
        let plist = try XCTUnwrap(NSDictionary(contentsOf: app.appendingPathComponent("Info.plist")) as? [String: Any])
        return plist["CFBundleIdentifier"] as? String
    }

    func testOnlyWildcardProfilesRejectBundleIDs() {
        func record(_ pattern: String) -> CertificateRecord {
            CertificateRecord(
                nickname: "", certificateName: "", teamName: "", teamID: "TEAM", profileName: "",
                applicationIdentifier: "TEAM.\(pattern)", creationDate: .now, expirationDate: .distantFuture,
                provisionsAllDevices: false, entitlements: [:])
        }
        XCTAssertFalse(record("*").rejects(bundleID: "org.other.app"))
        XCTAssertFalse(record("com.example.exact").rejects(bundleID: "org.other.app"), "exact IDs never block")
        XCTAssertTrue(record("com.example.*").rejects(bundleID: "org.other.app"))
        XCTAssertFalse(record("com.example.*").rejects(bundleID: "com.example.app"))
    }

    func testProblemOnlyReportsExpiredOrRevoked() {
        var cert = CertificateRecord(
            nickname: "", certificateName: "", teamName: "", teamID: "TEAM", profileName: "",
            applicationIdentifier: "TEAM.*", creationDate: .now, expirationDate: .distantFuture,
            provisionsAllDevices: false, entitlements: [:])
        XCTAssertNil(cert.problem)
        cert.revocation = .unknown
        XCTAssertNil(cert.problem, "an inconclusive check isn't a problem")
        cert.revocation = .revoked
        XCTAssertEqual(cert.problem, "Revoked")
        cert.expirationDate = .distantPast
        XCTAssertEqual(cert.problem, "Expired")
    }

    func testWildcardMismatchStillThrows() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test-prefixed.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }

        var options = SigningOptions()
        options.bundleID = "org.other.app"
        do {
            let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
            try? fm.removeItem(at: signed.directory)
            XCTFail("A wildcard mismatch should still throw")
        } catch {}
    }

    func testProvisioningFileCanBeOmitted() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        var options = SigningOptions()
        options.removeProvisioningFile = true
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }

        let out = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: out) }
        try fm.unzipItem(at: signed.ipaURL, to: out)
        let app = out.appendingPathComponent("Payload/Fixture.app")
        XCTAssertFalse(fm.fileExists(atPath: app.appendingPathComponent("embedded.mobileprovision").path))
        XCTAssertTrue(fm.fileExists(atPath: app.appendingPathComponent("_CodeSignature/CodeResources").path))
    }

    func testInjectsTweakAndFixesSubstratePath() async throws {
        let fm = FileManager.default
        let tweak = try fixture("FixtureTweak.dylib")
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        var options = SigningOptions()
        options.injectFiles = [tweak]
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }

        let out = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: out) }
        try fm.unzipItem(at: signed.ipaURL, to: out)
        let app = out.appendingPathComponent("Payload/Fixture.app")
        let injected = app.appendingPathComponent("Frameworks/FixtureTweak.dylib")

        XCTAssertTrue(Zsign.listDylibs(appExecutable: app.appendingPathComponent("Fixture").path)
            .contains("@rpath/FixtureTweak.dylib"))
        let tweakLinks = Zsign.listDylibs(appExecutable: injected.path)
        XCTAssertTrue(tweakLinks.contains("@rpath/CydiaSubstrate.framework/CydiaSubstrate"), "\(tweakLinks)")
        XCTAssertFalse(tweakLinks.contains("/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"))
        XCTAssertTrue(Zsign.checkSigned(appExecutable: injected.path), "injected dylib is signed too")

        // The tweak links Substrate, so ElleKit is bundled as CydiaSubstrate.framework and signed.
        let substrate = app.appendingPathComponent("Frameworks/CydiaSubstrate.framework/CydiaSubstrate")
        XCTAssertTrue(fm.fileExists(atPath: substrate.path), "ElleKit should be added")
        XCTAssertTrue(Zsign.checkSigned(appExecutable: substrate.path))
    }

    func testElleKitCanBeLeftOut() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        var options = SigningOptions()
        options.injectFiles = [try fixture("FixtureTweak.dylib")]
        options.bundleElleKit = false
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }

        let out = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: out) }
        try fm.unzipItem(at: signed.ipaURL, to: out)
        let frameworks = out.appendingPathComponent("Payload/Fixture.app/Frameworks")
        XCTAssertTrue(fm.fileExists(atPath: frameworks.appendingPathComponent("FixtureTweak.dylib").path))
        XCTAssertFalse(fm.fileExists(atPath: frameworks.appendingPathComponent("CydiaSubstrate.framework").path))
    }

    func testInjectsRootlessDebTweak() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        var options = SigningOptions()
        options.injectFiles = [try fixture("DebTweak.deb")]
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }

        let out = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: out) }
        try fm.unzipItem(at: signed.ipaURL, to: out)
        let app = out.appendingPathComponent("Payload/Fixture.app")
        let frameworks = app.appendingPathComponent("Frameworks")
        let tweak = frameworks.appendingPathComponent("DebTweak.dylib")

        XCTAssertEqual(Zsign.listDylibs(appExecutable: app.appendingPathComponent("Fixture").path)
            .filter { $0.hasPrefix("@rpath/") }, ["@rpath/DebTweak.dylib"], "only the tweak is injected")
        let links = try MachO.linkedDylibs(of: tweak)
        XCTAssertTrue(links.contains("@rpath/CydiaSubstrate.framework/CydiaSubstrate"), "grown rewrite: \(links)")
        XCTAssertTrue(links.contains("@rpath/libdebhelper.dylib"), "\(links)")
        XCTAssertFalse(links.contains { $0.hasPrefix("/usr/lib/libsubstrate") || $0.hasPrefix("/var/jb") }, "\(links)")
        XCTAssertEqual(Zsign.listDylibs(appExecutable: tweak.path), links, "zsign reads the rewritten commands too")
        XCTAssertTrue(Zsign.checkSigned(appExecutable: tweak.path))
        XCTAssertTrue(Zsign.checkSigned(appExecutable: frameworks.appendingPathComponent("libdebhelper.dylib").path))
        XCTAssertTrue(fm.fileExists(atPath: frameworks.appendingPathComponent("CydiaSubstrate.framework/CydiaSubstrate").path))
        XCTAssertTrue(fm.fileExists(atPath: app.appendingPathComponent("DebTweak.bundle/Info.plist").path))
        XCTAssertFalse(fm.fileExists(atPath: frameworks.appendingPathComponent("DebTweak.plist").path))
    }

    func testChangeLinkedDylibGrowsLoadCommand() throws {
        let fm = FileManager.default
        let folder = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: folder) }
        let binary = folder.appendingPathComponent("Tweak.dylib")
        try fm.copyItem(at: fixture("FixtureTweak.dylib"), to: binary)

        let old = "/Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate"
        let long = "@rpath/" + String(repeating: "Long", count: 30) + ".framework/Binary"
        XCTAssertTrue(try MachO.changeLinkedDylib(in: binary, from: old, to: long))
        XCTAssertFalse(try MachO.changeLinkedDylib(in: binary, from: old, to: long), "already rewritten")
        let links = try MachO.linkedDylibs(of: binary)
        XCTAssertTrue(links.contains(long))
        XCTAssertFalse(links.contains(old))
        XCTAssertEqual(Zsign.listDylibs(appExecutable: binary.path), links)

        // Shrinking back keeps the command size and leaves no trailing bytes of the long path.
        XCTAssertTrue(try MachO.changeLinkedDylib(in: binary, from: long, to: "@rpath/S"))
        XCTAssertTrue(try MachO.linkedDylibs(of: binary).contains("@rpath/S"))
    }

    func testMergesAppEntitlements() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let original = try XCTUnwrap(MachO.entitlements(of: source.appURL.appendingPathComponent("Fixture")),
                                     "re-run scripts/make-test-fixtures.sh: the fixture app needs entitlements")
        XCTAssertEqual(original["com.apple.developer.team-identifier"] as? String, "OLDTEAM001")
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        var options = SigningOptions()
        options.mergeEntitlements = true
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }
        XCTAssertFalse(fm.fileExists(atPath: signed.directory.appendingPathComponent("entitlements.plist").path))

        let out = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: out) }
        try fm.unzipItem(at: signed.ipaURL, to: out)
        let entitlements = try signedEntitlements(at: out.appendingPathComponent("Payload/Fixture.app/Fixture"))
        XCTAssertEqual(entitlements["application-identifier"] as? String, "TESTTEAM01.com.example.fixture")
        XCTAssertEqual(entitlements["com.apple.developer.team-identifier"] as? String, "TESTTEAM01")
        XCTAssertEqual(entitlements["get-task-allow"] as? Bool, true, "the profile decides get-task-allow")
        XCTAssertEqual(entitlements["keychain-access-groups"] as? [String],
                       ["TESTTEAM01.com.example.fixture", "TESTTEAM01.com.example.shared"])
        XCTAssertNil(entitlements["com.apple.security.application-groups"], "not granted by the profile")
    }

    // MARK: - Real signatures

    /// Signs the fixture app and returns the code signature blobs of its executable, by slot number.
    private func signatureBlobs(p12: String = "test.p12", entitlements: [String: Any]? = nil) async throws -> [UInt32: Data] {
        let fm = FileManager.default
        let work = try Paths.newTempDirectory()
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture(p12), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: work)
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        var options = SigningOptions()
        if let entitlements {
            let file = work.appendingPathComponent("custom.plist")
            try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0).write(to: file)
            options.entitlementsFile = file
        }
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        defer { try? fm.removeItem(at: signed.directory) }
        try fm.unzipItem(at: signed.ipaURL, to: work)
        let data = try Data(contentsOf: work.appendingPathComponent("Payload/Fixture.app/Fixture"))
        func word(_ offset: Int) -> Int { data[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) } }
        // The signature is last in the file; find its header (0xfade0cc0).
        let start = try XCTUnwrap(data.range(of: Data([0xfa, 0xde, 0x0c, 0xc0]), options: .backwards)?.lowerBound)
        var blobs: [UInt32: Data] = [:]
        for index in 0..<word(start + 8) {
            let entry = start + 12 + index * 8
            let blob = start + word(entry + 4)
            blobs[UInt32(word(entry))] = data.subdata(in: (blob + 8)..<(blob + word(blob + 4)))
        }
        return blobs
    }

    func testSignedAppsCarryACertificateSignature() async throws {
        let blobs = try await signatureBlobs()
        let cms = try XCTUnwrap(blobs[0x10000], "no CMS signature")
        XCTAssertNotNil(cms.range(of: Data("Apple Development: Fixture".utf8)), "the signing certificate")
        XCTAssertNotNil(cms.range(of: Data("Fixture Intermediate".utf8)), "the issuer from the p12")
        XCTAssertNil(blobs[0x1000], "SHA-256 only, with no alternate code directory")
    }

    func testCertificateWithUnknownIssuerFailsInsteadOfSucceeding() async throws {
        do {
            _ = try await signatureBlobs(p12: "test-nochain.p12")
            XCTFail("an app that couldn't get a signature must not count as signed")
        } catch let error as AppError {
            XCTAssertTrue(error.message.hasPrefix("Signing failed"), error.message)
        }
    }

    /// Expected bytes are from Apple's codesign for the same entitlements.
    func testIntegerEntitlementsAreEncodedLikeCodesign() async throws {
        for (value, expected) in [
            (0, "700d020101b0083006 0c016e 020100"), (5, "700d020101b0083006 0c016e 020105"),
            (128, "700e020101b0093007 0c016e 02020080"), (300, "700e020101b0093007 0c016e 0202012c"),
            (-1, "700d020101b0083006 0c016e 0201ff"),
        ] {
            let der = try await signatureBlobs(entitlements: ["n": value])[7]
            XCTAssertEqual(der?.map { String(format: "%02x", $0) }.joined(), expected.replacingOccurrences(of: " ", with: ""), "\(value)")
        }
    }

    func testWildcardEntitlementsWithoutKeychainGroupsStayWithoutThem() async throws {
        let blobs = try await signatureBlobs(entitlements: ["application-identifier": "TESTTEAM01.*"])
        let xml = try XCTUnwrap(blobs[5])
        let entitlements = try PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any]
        XCTAssertEqual(entitlements as? [String: String], ["application-identifier": "TESTTEAM01.com.example.fixture"])
    }

    func testRevocationCheckFindsTheIssuerInTheP12() async throws {
        func check(_ p12: String) async throws -> String? {
            let cert = try CertificateImporter.importCertificate(
                p12: fixture(p12), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
            defer {
                try? FileManager.default.removeItem(at: cert.directory)
                Keychain.delete(cert.id.uuidString)
            }
            return await CertificateImporter.checkRevocation(cert).1
        }
        // The fixture names no status server, so finding the issuer gets as far as looking for one.
        let chained = try await check("test.p12"), unchained = try await check("test-nochain.p12")
        XCTAssertEqual(chained, "No AIA (OCSP) extension found in certificate")
        XCTAssertEqual(unchained?.hasPrefix("Unable to determine issuer"), true, unchained ?? "nil")
    }

    // MARK: - Speed: digest cache, folder clone, in-place growth

    /// Every bundle's CodeResources lists the SHA-1 and SHA-256 of the files actually in it.
    private func assertSealsMatchFiles(in app: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let fm = FileManager.default
        var seals: [URL] = []
        let walker = try XCTUnwrap(fm.enumerator(at: app, includingPropertiesForKeys: nil))
        for case let url as URL in walker
        where url.lastPathComponent == "CodeResources" && url.deletingLastPathComponent().lastPathComponent == "_CodeSignature" {
            seals.append(url)
        }
        XCTAssertGreaterThanOrEqual(seals.count, 2, "the app and its framework are sealed", file: file, line: line)
        var checked = 0
        for seal in seals {
            let bundle = seal.deletingLastPathComponent().deletingLastPathComponent()
            let plist = try XCTUnwrap(NSDictionary(contentsOf: seal) as? [String: Any], file: file, line: line)
            // A bundle with only its executable and Info.plist has none: both are sealed another way.
            let files2 = try XCTUnwrap(plist["files2"] as? [String: [String: Any]], file: file, line: line)
            checked += files2.count
            for (path, entry) in files2 {
                let data = try Data(contentsOf: bundle.appendingPathComponent(path))
                XCTAssertEqual(entry["hash"] as? Data, Data(Insecure.SHA1.hash(data: data)), "\(bundle.lastPathComponent)/\(path)", file: file, line: line)
                XCTAssertEqual(entry["hash2"] as? Data, Data(SHA256.hash(data: data)), "\(bundle.lastPathComponent)/\(path)", file: file, line: line)
            }
        }
        XCTAssertGreaterThan(checked, 3, file: file, line: line)
    }

    private func digestCacheEntries(_ url: URL) throws -> [String: [String]] {
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.first, "zsign-digests 2")
        var entries: [String: [String]] = [:]
        for line in lines.dropFirst() {
            let fields = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false).map(String.init)
            XCTAssertEqual(fields.count, 6)
            entries[fields[5]] = Array(fields[0..<5])
        }
        return entries
    }

    private func signAndUnpack(_ source: LibraryApp, with cert: CertificateRecord, options: SigningOptions = SigningOptions()) async throws -> (app: URL, cleanup: () -> Void) {
        let fm = FileManager.default
        let signed = try await Signer.shared.sign(source, with: cert, options: options) { _ in }
        let out = try Paths.newTempDirectory()
        try fm.unzipItem(at: signed.ipaURL, to: out)
        return (out.appendingPathComponent("Payload/Fixture.app"), {
            try? fm.removeItem(at: signed.directory)
            try? fm.removeItem(at: out)
        })
    }

    func testSigningKeepsDigestsAndReusesThemWhenFilesChange() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test-prefixed.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: source.digestCacheURL)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        try? fm.removeItem(at: source.digestCacheURL)

        let first = try await signAndUnpack(source, with: cert)
        defer { first.cleanup() }
        try assertSealsMatchFiles(in: first.app)
        let entries = try digestCacheEntries(source.digestCacheURL)
        XCTAssertNotNil(entries["AppIcon60x60@2x.png"], "resources are kept")
        XCTAssertNotNil(entries["Frameworks/Helper.framework/Info.plist"], "nested bundles' files too")
        for binary in ["Fixture", "Frameworks/Helper.framework/Helper"] {
            XCTAssertNil(entries[binary], "signing changes binaries, so their digests aren't kept")
        }
        XCTAssertFalse(entries.keys.contains { $0.hasSuffix("CodeResources") || $0.hasSuffix("embedded.mobileprovision") })

        // Signed again with the cache, changing files: the seals still match what's in the app.
        var options = SigningOptions()
        options.appName = "Renamed"
        options.bundleID = "com.example.renamed"
        options.enableFileSharing = true
        options.removeURLSchemes = true
        options.customIcon = UIImage(contentsOfFile: source.iconURL.path)?.pngData()
        let second = try await signAndUnpack(source, with: cert, options: options)
        defer { second.cleanup() }
        try assertSealsMatchFiles(in: second.app)
    }

    func testDigestsThatNoLongerMatchAFileAreIgnored() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: source.digestCacheURL)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        // A wrong digest for the icon, recorded with another modification time, and a damaged line.
        let icon = source.appURL.appendingPathComponent("AppIcon60x60@2x.png")
        let attributes = try fm.attributesOfItem(atPath: icon.path)
        let size = try XCTUnwrap(attributes[.size] as? NSNumber).int64Value
        let modified = Int64(try XCTUnwrap(attributes[.modificationDate] as? Date).timeIntervalSince1970)
        let wrong1 = Data(repeating: 1, count: 20).base64EncodedString(), wrong256 = Data(repeating: 2, count: 32).base64EncodedString()
        try fm.createDirectory(at: Paths.digestCache, withIntermediateDirectories: true)
        try "zsign-digests 2\n\(size)\t\(modified + 7)\t0\t\(wrong1)\t\(wrong256)\tAppIcon60x60@2x.png\nnot\ta\tline\n"
            .write(to: source.digestCacheURL, atomically: true, encoding: .utf8)

        let signed = try await signAndUnpack(source, with: cert)
        defer { signed.cleanup() }
        try assertSealsMatchFiles(in: signed.app)
        XCTAssertNotEqual(try digestCacheEntries(source.digestCacheURL)["AppIcon60x60@2x.png"]?[3], wrong1, "replaced by the real digest")
    }

    func testDigestsThatStillMatchAFileAreReused() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: source.digestCacheURL)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        // A deliberately wrong digest recorded with the icon's exact size and modification time: signing trusts it,
        // which shows the cache is used (the copy being signed keeps the original's dates).
        var info = stat()
        XCTAssertEqual(lstat(source.appURL.appendingPathComponent("AppIcon60x60@2x.png").path, &info), 0)
        let planted1 = Data(repeating: 1, count: 20), planted256 = Data(repeating: 2, count: 32)
        try fm.createDirectory(at: Paths.digestCache, withIntermediateDirectories: true)
        try "zsign-digests 2\n\(info.st_size)\t\(info.st_mtimespec.tv_sec)\t\(info.st_mtimespec.tv_nsec)\t\(planted1.base64EncodedString())\t\(planted256.base64EncodedString())\tAppIcon60x60@2x.png\n"
            .write(to: source.digestCacheURL, atomically: true, encoding: .utf8)

        let signed = try await signAndUnpack(source, with: cert)
        defer { signed.cleanup() }
        let plist = try XCTUnwrap(NSDictionary(contentsOf: signed.app.appendingPathComponent("_CodeSignature/CodeResources")) as? [String: Any])
        let entry = try XCTUnwrap((plist["files2"] as? [String: [String: Any]])?["AppIcon60x60@2x.png"])
        XCTAssertEqual(entry["hash"] as? Data, planted1)
        XCTAssertEqual(entry["hash2"] as? Data, planted256)
    }

    func testPrehashKeepsResourceDigestsForTheFirstSigning() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: source.digestCacheURL)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        try fm.createDirectory(at: Paths.digestCache, withIntermediateDirectories: true)
        try? fm.removeItem(at: source.digestCacheURL)
        XCTAssertTrue(Zsign.prehash(appPath: source.appURL.path, cachePath: source.digestCacheURL.path))
        let entries = try digestCacheEntries(source.digestCacheURL)
        XCTAssertNotNil(entries["AppIcon60x60@2x.png"])
        XCTAssertNotNil(entries["Info.plist"])
        XCTAssertNil(entries["Fixture"], "binaries are left for signing")
        XCTAssertNil(entries["Frameworks/Helper.framework/Helper"])
        XCTAssertNil(entries["_CodeSignature/CodeResources"])

        let signed = try await signAndUnpack(source, with: cert)
        defer { signed.cleanup() }
        try assertSealsMatchFiles(in: signed.app)
    }

    /// The fixture app and a certificate for it, removed again when the test ends.
    private func importFixture(_ ipa: URL? = nil) throws -> (LibraryApp, CertificateRecord) {
        let source = try AppImporter.importIPA(at: ipa ?? fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        addTeardownBlock {
            try? FileManager.default.removeItem(at: source.directory)
            try? FileManager.default.removeItem(at: source.digestCacheURL)
            try? FileManager.default.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        return (source, cert)
    }

    func testDigestsOfOneTweakAreNeverUsedForAnother() async throws {
        let fm = FileManager.default
        let (source, cert) = try importFixture()
        // Two versions of a tweak whose resource has the same path, size and date, as files from an archive often do.
        for text in ["first!", "second"] {
            let folder = try Paths.newTempDirectory()
            defer { try? fm.removeItem(at: folder) }
            let tweak = folder.appendingPathComponent("Tweak.framework", isDirectory: true)
            try fm.createDirectory(at: tweak, withIntermediateDirectories: true)
            try fm.copyItem(at: fixture("FixtureTweak.dylib"), to: tweak.appendingPathComponent("Tweak"))
            let info: NSDictionary = ["CFBundleIdentifier": "com.example.tweak", "CFBundleExecutable": "Tweak"]
            XCTAssertTrue(info.write(to: tweak.appendingPathComponent("Info.plist"), atomically: true))
            let resource = tweak.appendingPathComponent("resource.txt")
            try Data(text.utf8).write(to: resource)
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_600_000_000)], ofItemAtPath: resource.path)
            var options = SigningOptions()
            options.injectFiles = [tweak]
            let signed = try await signAndUnpack(source, with: cert, options: options)
            defer { signed.cleanup() }
            try assertSealsMatchFiles(in: signed.app)
        }
    }

    func testPrehashKeepsTheNewDigestOfAChangedFile() throws {
        let fm = FileManager.default
        let (source, _) = try importFixture()
        try fm.createDirectory(at: Paths.digestCache, withIntermediateDirectories: true)
        XCTAssertTrue(Zsign.prehash(appPath: source.appURL.path, cachePath: source.digestCacheURL.path))
        let before = try digestCacheEntries(source.digestCacheURL)
        let icon = source.appURL.appendingPathComponent("AppIcon60x60@2x.png")
        try Data("changed".utf8).write(to: icon)
        XCTAssertTrue(Zsign.prehash(appPath: source.appURL.path, cachePath: source.digestCacheURL.path))
        let after = try digestCacheEntries(source.digestCacheURL)
        XCTAssertEqual(after.count, before.count)
        XCTAssertEqual(after["AppIcon60x60@2x.png"]?[3], Data(Insecure.SHA1.hash(data: Data("changed".utf8))).base64EncodedString())
    }

    func testExecutableNamesMatchHoweverTheyAreSpelled() async throws {
        // An accent can be one code point or two. The file system treats both as the same name; the bytes differ.
        let fm = FileManager.default
        let composed = "Fixtur\u{E9}", decomposed = "Fixture\u{301}"
        for (onDisk, inPlist) in [(composed, composed), (composed, decomposed), (decomposed, composed), (decomposed, decomposed)] {
            let folder = try Paths.newTempDirectory()
            defer { try? fm.removeItem(at: folder) }
            try ArchiveBudget.unzip(fixture("Fixture.ipa"), to: folder)
            let app = folder.appendingPathComponent("Payload/Fixture.app")
            for (bundle, name) in [(app, "Fixture"), (app.appendingPathComponent("Frameworks/Helper.framework"), "Helper")] {
                XCTAssertEqual(rename(bundle.path + "/" + name, bundle.path + "/" + onDisk), 0)
                let plist = try XCTUnwrap(NSMutableDictionary(contentsOf: bundle.appendingPathComponent("Info.plist")))
                plist["CFBundleExecutable"] = inPlist
                XCTAssertTrue(plist.write(to: bundle.appendingPathComponent("Info.plist"), atomically: true))
            }
            let ipa = folder.appendingPathComponent("renamed.ipa")
            try IPAWriter.zip(folder.appendingPathComponent("Payload"), to: ipa, compress: false)
            let (source, cert) = try importFixture(ipa)
            let signed = try await signAndUnpack(source, with: cert)
            defer { signed.cleanup() }
            let spelling = "\(onDisk.unicodeScalars.count) on disk, \(inPlist.unicodeScalars.count) in Info.plist"
            for bundle in [signed.app, signed.app.appendingPathComponent("Frameworks/Helper.framework")] {
                let seal = try XCTUnwrap(NSDictionary(contentsOf: bundle.appendingPathComponent("_CodeSignature/CodeResources")) as? [String: Any])
                XCTAssertNil((seal["files2"] as? [String: Any])?[onDisk], "\(bundle.lastPathComponent): \(spelling)")
                XCTAssertNil((seal["files"] as? [String: Any])?[onDisk], "\(bundle.lastPathComponent): \(spelling)")
            }
        }
    }

    func testInfoPlistCanBeALinkInsideTheApp() async throws {
        let fm = FileManager.default
        let (source, cert) = try importFixture()
        let folder = source.appURL.appendingPathComponent("Resources", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try fm.moveItem(at: source.appURL.appendingPathComponent("Info.plist"), to: folder.appendingPathComponent("Info.plist"))
        try fm.createSymbolicLink(atPath: source.appURL.appendingPathComponent("Info.plist").path, withDestinationPath: "Resources/Info.plist")
        let signed = try await signAndUnpack(source, with: cert)
        defer { signed.cleanup() }
        try assertSealsMatchFiles(in: signed.app)
    }

    func testLinksToUnreadableFilesAreHashedByContent() throws {
        let fm = FileManager.default
        let (source, cert) = try importFixture()
        for index in 0..<20 {
            let target = source.appURL.appendingPathComponent("z\(index).txt")
            try Data("contents".utf8).write(to: target)
            try fm.createSymbolicLink(atPath: source.appURL.appendingPathComponent("a\(index)").path, withDestinationPath: target.lastPathComponent)
            try fm.setAttributes([.posixPermissions: 0o200], ofItemAtPath: target.path)
        }
        try fm.createSymbolicLink(atPath: source.appURL.appendingPathComponent("nowhere").path, withDestinationPath: "missing")
        // zsign alone, on the imported app: copying an app with files like these already fails.
        XCTAssertTrue(Zsign.sign(appPath: source.appURL.path, provisionPath: cert.profileURL.path, p12Path: cert.p12URL.path, p12Password: "fixture"))
        let seal = try XCTUnwrap(NSDictionary(contentsOf: source.appURL.appendingPathComponent("_CodeSignature/CodeResources")) as? [String: Any])
        let files = try XCTUnwrap(seal["files2"] as? [String: [String: Any]])
        for index in 0..<20 {
            XCTAssertEqual(files["a\(index)"]?["hash2"] as? Data, Data(SHA256.hash(data: Data("contents".utf8))))
        }
        XCTAssertEqual(files["nowhere"]?["hash2"] as? Data, Data(SHA256.hash(data: Data())), "as before")
    }

    func testCancelledPrehashSavesNothing() throws {
        let (source, _) = try importFixture()
        let fm = FileManager.default
        try fm.createDirectory(at: Paths.digestCache, withIntermediateDirectories: true)
        let ticket = Zsign.prehashTicket()
        Zsign.cancelPrehash()
        XCTAssertFalse(Zsign.prehash(appPath: source.appURL.path, cachePath: source.digestCacheURL.path, ticket: ticket))
        XCTAssertFalse(fm.fileExists(atPath: source.digestCacheURL.path))
        XCTAssertTrue(Zsign.prehash(appPath: source.appURL.path, cachePath: source.digestCacheURL.path))
        XCTAssertTrue(fm.fileExists(atPath: source.digestCacheURL.path))
    }

    func testBinaryWithoutRoomForASignatureCommandIsRefused() async throws {
        let (source, cert) = try importFixture()
        // The unsigned framework binary, with its code said to start 8 bytes after the load commands; the command
        // that points to a signature takes 16.
        let binary = source.appURL.appendingPathComponent("Frameworks/Helper.framework/Helper")
        var data = try Data(contentsOf: binary)
        func word(_ offset: Int) -> Int { (0..<4).reduce(0) { $0 | Int(data[offset + $1]) << (8 * $1) } }
        func name(_ offset: Int) -> String { String(decoding: data[offset..<(offset + 16)].prefix { $0 != 0 }, as: UTF8.self) }
        XCTAssertEqual(word(0), 0xFEED_FACF)
        let end = 32 + word(20) + 8
        var command = 32, patched = false
        for _ in 0..<word(16) {
            if word(command) == 0x19, name(command + 8) == "__TEXT" {
                for section in 0..<word(command + 64) where name(command + 72 + section * 80) == "__text" {
                    let field = command + 72 + section * 80 + 48
                    for byte in 0..<4 { data[field + byte] = UInt8(truncatingIfNeeded: end >> (8 * byte)) }
                    patched = true
                }
            }
            command += word(command + 4)
        }
        XCTAssertTrue(patched)
        try data.write(to: binary, options: .atomic)
        do {
            let signed = try await signAndUnpack(source, with: cert)
            signed.cleanup()
            XCTFail("signed a binary by writing over its code")
        } catch {}
    }

    func testSignedBinariesStayExecutable() async throws {
        let fm = FileManager.default
        let source = try AppImporter.importIPA(at: fixture("Fixture.ipa"))
        let cert = try CertificateImporter.importCertificate(
            p12: fixture("test.p12"), profile: fixture("test.mobileprovision"), password: "fixture", nickname: "")
        defer {
            try? fm.removeItem(at: source.directory)
            try? fm.removeItem(at: source.digestCacheURL)
            try? fm.removeItem(at: cert.directory)
            Keychain.delete(cert.id.uuidString)
        }
        let signed = try await signAndUnpack(source, with: cert)
        defer { signed.cleanup() }
        // Helper has no signature, so zsign makes room for one; that used to swap in a copy without execute permission.
        for binary in ["Fixture", "Frameworks/Helper.framework/Helper"] {
            let mode = try XCTUnwrap(fm.attributesOfItem(atPath: signed.app.appendingPathComponent(binary).path)[.posixPermissions] as? NSNumber).intValue
            XCTAssertNotEqual(mode & 0o111, 0, "\(binary) is executable (\(String(mode, radix: 8)))")
            XCTAssertTrue(Zsign.checkSigned(appExecutable: signed.app.appendingPathComponent(binary).path))
        }
    }

    func testCloneIsAnIndependentCopyWithTheSameDates() throws {
        let fm = FileManager.default
        let folder = try Paths.newTempDirectory()
        defer { try? fm.removeItem(at: folder) }
        let source = folder.appendingPathComponent("A.app/Sub", isDirectory: true)
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        let file = source.appendingPathComponent("file.txt")
        try Data("original".utf8).write(to: file)
        let date = Date(timeIntervalSince1970: 1_600_000_000)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        try fm.createSymbolicLink(atPath: source.appendingPathComponent("link").path, withDestinationPath: "file.txt")

        let copy = folder.appendingPathComponent("B.app")
        try Signer.cloneOrCopy(folder.appendingPathComponent("A.app"), to: copy)
        let copied = copy.appendingPathComponent("Sub/file.txt")
        XCTAssertEqual(try fm.attributesOfItem(atPath: copied.path)[.modificationDate] as? Date, date)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: copy.appendingPathComponent("Sub/link").path), "file.txt")
        try Data("changed".utf8).write(to: copied)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "original")
        XCTAssertThrowsError(try Signer.cloneOrCopy(folder.appendingPathComponent("A.app"), to: copy), "never over an existing folder")
    }
}
