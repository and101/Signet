import Foundation

/// A newer version of a library app offered by one of the user's sources.
struct SourceUpdate: Identifiable, Hashable {
    /// The app's original bundle ID, which stays the same however it was re-signed.
    let bundleID: String
    let name: String
    let localVersion: String
    let remoteVersion: String
    let downloadURL: URL
    let sourceName: String
    let iconURL: URL?
    /// Recorded on the download, so the updated copy can be matched again next time.
    var origin: SourceOrigin?
    var id: String { bundleID }
}

/// An app as one source offers it.
struct SourceOffer {
    let sourceName: String
    /// Nil when the source isn't known, e.g. in tests.
    var sourceID: UUID?
    let app: SourceApp
}

/// Matches library apps to source apps and finds newer versions.
enum SourceUpdates {
    /// Compares version strings numerically, so 1.10 is newer than 1.9 and "v2.0" equals "2.0".
    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        normalize(lhs).compare(normalize(rhs), options: [.numeric, .caseInsensitive])
    }

    private static func normalize(_ version: String) -> String {
        var trimmed = version.trimmingCharacters(in: .whitespaces)
        if trimmed.first == "v" || trimmed.first == "V" { trimmed.removeFirst() }
        // "2.0" and "2" are the same version.
        while trimmed.hasSuffix(".0") { trimmed.removeLast(2) }
        return trimmed
    }

    /// The bundle ID an app is grouped under: the one it was imported with, before any re-signing.
    static func key(for app: LibraryApp) -> String {
        app.originalBundleID ?? app.bundleID
    }

    /// The highest version among builds with a download; of equal versions, the latest dated.
    static func newest(_ builds: [SourceAppVersion]) -> (version: String, url: URL, build: SourceAppVersion)? {
        builds.compactMap { build in build.version.nonEmpty.flatMap { v in build.downloadURL.map { (version: v, url: $0, build: build) } } }
            .max { a, b in
                let order = compare(a.version, b.version)
                if order != .orderedSame { return order == .orderedAscending }
                return (SourceDate.parse(a.build.date) ?? .distantPast) < (SourceDate.parse(b.build.date) ?? .distantPast)
            }
    }

    /// The highest version an app offers with a download, from any of its builds. The first listed isn't always
    /// the highest: an older version can be republished later, and undated builds have no order to go by.
    static func newestBuild(of app: SourceApp) -> (version: String, url: URL, build: SourceAppVersion)? { newest(app.allBuilds) }

    static func find(library: [LibraryApp], offers: [(sourceName: String, app: SourceApp)],
                     excluded: Set<String> = []) -> [String: SourceUpdate] {
        find(library: library, offers: offers.map { SourceOffer(sourceName: $0.sourceName, app: $0.app) }, excluded: excluded)
    }

    /// Finds updates for library apps.
    /// - Parameters:
    ///   - library: every library app; versions of the same app (imported or signed) are grouped by original bundle ID.
    ///   - offers: apps from the user's sources, with the source they came from.
    ///   - excluded: original bundle IDs to skip, e.g. apps tracked through GitHub instead.
    /// - Returns: one update per app, keyed by original bundle ID.
    static func find(library: [LibraryApp], offers: [SourceOffer], excluded: Set<String> = []) -> [String: SourceUpdate] {
        let groups = Dictionary(grouping: library, by: key(for:))
        var byBundleID: [String: [SourceOffer]] = [:]
        for offer in offers {
            // Only apps in the library are worth looking into.
            guard let id = offer.app.bundleIdentifier, groups[id] != nil, !excluded.contains(id) else { continue }
            byBundleID[id, default: []].append(offer)
        }

        typealias Choice = (offer: SourceOffer, build: (version: String, url: URL, build: SourceAppVersion), local: LibraryApp)
        var updates: [String: SourceUpdate] = [:]
        for (bundleID, copies) in groups {
            guard let candidates = byBundleID[bundleID] else { continue }
            // Some sources reuse a bundle ID for different apps, or list variants of one, so a bundle ID alone isn't
            // enough. First tie each copy to the source app (and variant) it came from, then compare each of those
            // apps with every copy tied to it.
            struct Key: Hashable { let offer: Int; let variant: String? }
            var assigned: [Key: [LibraryApp]] = [:]
            var tracked = false
            for copy in copies {
                if let origin = copy.sourceOrigin {
                    // Recorded when it was downloaded. If that source app is gone, the copy gets no updates rather than
                    // another app's: a renamed app is found again only when its source has one app with this bundle ID.
                    tracked = true
                    let fromSource = candidates.indices.filter { candidates[$0].sourceID == origin.sourceID }
                    let exact = fromSource.filter { candidates[$0].app.id == origin.appID }
                    if let offer = exact.first ?? (fromSource.count == 1 ? fromSource.first : nil) {
                        assigned[Key(offer: offer, variant: origin.variant), default: []].append(copy)
                    }
                } else if let url = copy.sourceURL {
                    // Older copies: every offer still listing their download, on that build's variant (a build
                    // without a label is its own variant, not "any").
                    for (offer, candidate) in candidates.enumerated() {
                        if let build = candidate.app.allBuilds.first(where: { $0.downloadURL?.absoluteString == url }) {
                            tracked = true
                            assigned[Key(offer: offer, variant: build.variant), default: []].append(copy)
                        }
                    }
                }
            }

            var choices: [Choice] = []
            for (key, mine) in assigned {
                if let choice = choose(candidates[key.offer], variant: key.variant, copies: mine, sameVersion: true) {
                    choices.append(choice)
                }
            }

            // Only when no copy could be tied to a source app: offers named like a library copy, or all of them when
            // they're all one app, and only higher versions. A copy that's up to date with its own source mustn't be
            // offered a different app that happens to share its name.
            if !tracked {
                func normalized(_ name: String) -> String { name.trimmingCharacters(in: .whitespaces).lowercased() }
                let named = candidates.filter { offer in copies.contains { normalized($0.name) == normalized(offer.app.displayName) } }
                let oneApp = Set(candidates.map { normalized($0.app.displayName) }).count == 1
                for offer in named.isEmpty ? (oneApp ? candidates : []) : named {
                    let variants = Set(offer.app.allBuilds.map(\.variant))
                    // Variants of one app with no way to tell which the library has: don't guess.
                    guard variants.count <= 1 else { continue }
                    let relevant = named.isEmpty ? copies : copies.filter { normalized($0.name) == normalized(offer.app.displayName) }
                    if let choice = choose(offer, variant: variants.first ?? nil, copies: relevant, sameVersion: false) {
                        choices.append(choice)
                    }
                }
            }

            guard let best = choices.max(by: { a, b in
                let order = compare(a.build.version, b.build.version)
                if order != .orderedSame { return order == .orderedAscending }
                return (SourceDate.parse(a.build.build.date) ?? .distantPast) < (SourceDate.parse(b.build.build.date) ?? .distantPast)
            }) else { continue }
            updates[bundleID] = SourceUpdate(
                bundleID: bundleID, name: best.offer.app.displayName,
                localVersion: best.local.sourceOrigin?.label ?? best.local.version,
                remoteVersion: best.build.build.label ?? best.build.version,
                downloadURL: best.build.url, sourceName: best.offer.sourceName, iconURL: best.offer.app.iconURL,
                origin: best.offer.sourceID.map { SourceOrigin(sourceID: $0, app: best.offer.app, build: best.build.build) })
        }
        return updates
    }

    /// The version a copy is compared by: the source build's, when recorded, since signing can change the copy's own.
    static func comparedVersion(_ copy: LibraryApp) -> String {
        copy.sourceOrigin?.version.nonEmpty ?? copy.version
    }

    /// The newest build of one variant, if it's an update for the newest of these copies. With `sameVersion`, a newer
    /// release of the version the library has also counts: a tweak updated on the same base app.
    private static func choose(_ offer: SourceOffer, variant: String?, copies: [LibraryApp], sameVersion: Bool)
        -> (offer: SourceOffer, build: (version: String, url: URL, build: SourceAppVersion), local: LibraryApp)? {
        guard let local = copies.max(by: { compare(comparedVersion($0), comparedVersion($1)) == .orderedAscending }),
              let build = newest(offer.app.allBuilds.filter { $0.variant == variant }) else { return nil }
        switch compare(build.version, comparedVersion(local)) {
        case .orderedDescending:
            return (offer, build, local)
        case .orderedSame where sameVersion:
            let current = copies.filter { compare(comparedVersion($0), comparedVersion(local)) == .orderedSame }
            guard isNewerRelease(build.build, than: current) else { return nil }
            return (offer, build, local)
        default:
            return nil
        }
    }

    /// Whether a build of the same version is a newer release than these copies. Marketing versions decide when the
    /// build and the copies have them ("1.4.1 (Reddit 2026.46.0)" over "1.4.0 (…)"), so a mirror or re-upload of the
    /// same release doesn't count. Otherwise: a different download, released on a later day than the newest copy.
    static func isNewerRelease(_ build: SourceAppVersion, than copies: [LibraryApp]) -> Bool {
        guard let url = build.downloadURL?.absoluteString, !copies.contains(where: { $0.sourceURL == url }) else { return false }
        if let marketing = build.marketingVersion.nonEmpty {
            let known = copies.compactMap { $0.sourceOrigin?.marketingVersion.nonEmpty }
            if !known.isEmpty, known.count == copies.count {
                return known.allSatisfy { compare(marketing, $0) == .orderedDescending }
            }
        }
        guard let (released, zoned) = SourceDate.parseZoned(build.date) else { return false }
        return copies.allSatisfy { copy in
            if let recorded = SourceDate.parse(copy.sourceOrigin?.date) { return released > recorded }
            // Only when it was added is known: compare days, so a build dated the day it was downloaded isn't newer.
            guard !zoned else { return released > copy.dateAdded }
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(identifier: "UTC")!
            let releaseDay = utc.dateComponents([.year, .month, .day], from: released)
            let addedDay = Calendar.current.dateComponents([.year, .month, .day], from: copy.dateAdded)
            return (releaseDay.year!, releaseDay.month!, releaseDay.day!) > (addedDay.year!, addedDay.month!, addedDay.day!)
        }
    }
}
