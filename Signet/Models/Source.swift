import Foundation

/// AltStore-compatible source (the format used by most public app repos).
struct SourceRepository: Codable, Hashable {
    var name: String?
    var identifier: String?
    var subtitle: String?
    var iconURL: URL?
    var tintColor: String?
    var apps: [SourceApp]
    var news: [SourceNews] = []
    /// Bundle IDs the source highlights.
    var featuredApps: [String] = []
    var headerURL: URL?
    var website: URL?
    var description: String?

    enum CodingKeys: String, CodingKey {
        case name, identifier, subtitle, iconURL, tintColor, apps, news, featuredApps, headerURL, website, description
    }

    /// The featured apps in the source's order. A featured bundle ID shared by several apps shows each of them once.
    var featured: [SourceApp] {
        var seen = Set<String>()
        return featuredApps.flatMap { id in apps.filter { $0.bundleIdentifier == id } }.filter { seen.insert($0.id).inserted }
    }

    /// The app a news item is about, when its ID names exactly one; otherwise the item opens its own link.
    func app(forNews item: SourceNews) -> SourceApp? {
        guard let id = item.appID.nonEmpty else { return nil }
        let matches = apps.filter { $0.bundleIdentifier == id }
        return matches.count == 1 ? matches[0] : nil
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try? c.decodeIfPresent(String.self, forKey: .name)
        identifier = try? c.decodeIfPresent(String.self, forKey: .identifier)
        subtitle = try? c.decodeIfPresent(String.self, forKey: .subtitle)
        iconURL = try? c.decodeIfPresent(URL.self, forKey: .iconURL)
        tintColor = try? c.decodeIfPresent(String.self, forKey: .tintColor)
        // Skip individual malformed apps instead of failing the whole source.
        let lossy = (try? c.decodeIfPresent([Lossy<SourceApp>].self, forKey: .apps)) ?? []
        apps = SourceApp.merging(lossy.compactMap(\.value))
        news = ((try? c.decodeIfPresent([Lossy<SourceNews>].self, forKey: .news)) ?? []).compactMap(\.value)
        featuredApps = (try? c.decodeIfPresent([String].self, forKey: .featuredApps)) ?? []
        headerURL = try? c.decodeIfPresent(URL.self, forKey: .headerURL)
        website = try? c.decodeIfPresent(URL.self, forKey: .website)
        description = try? c.decodeIfPresent(String.self, forKey: .description)
    }
}

/// A news item a source shows above its apps.
struct SourceNews: Codable, Hashable, Identifiable {
    var identifier: String?
    var title: String
    var caption: String?
    var date: String?
    var tintColor: String?
    var imageURL: URL?
    var url: URL?
    /// The bundle ID of an app the item is about.
    var appID: String?

    var id: String { identifier ?? title + (date ?? "") }
}

/// App screenshots in any of the forms sources use: a list of URLs, a list of `{imageURL}` objects, or the same
/// split by device (`{"iphone": […], "ipad": […]}`). Never fails to decode; unreadable entries are skipped.
struct SourceScreenshots: Codable, Hashable {
    var iphone: [URL] = []
    var ipad: [URL] = []

    private enum DeviceKeys: String, CodingKey { case iphone, ipad }
    private struct Item: Decodable {
        let url: URL?
        init(from decoder: Decoder) throws {
            if let string = try? decoder.singleValueContainer().decode(String.self) {
                url = URL(string: string)
            } else {
                url = try? decoder.container(keyedBy: Keys.self).decode(URL.self, forKey: .imageURL)
            }
        }
        enum Keys: String, CodingKey { case imageURL }
    }

    init(iphone: [URL] = [], ipad: [URL] = []) {
        self.iphone = iphone
        self.ipad = ipad
    }

    init(from decoder: Decoder) throws {
        if let list = try? decoder.singleValueContainer().decode([Lossy<Item>].self) {
            iphone = list.compactMap { $0.value?.url }
        } else if let devices = try? decoder.container(keyedBy: DeviceKeys.self) {
            iphone = ((try? devices.decodeIfPresent([Lossy<Item>].self, forKey: .iphone)) ?? []).compactMap { $0.value?.url }
            ipad = ((try? devices.decodeIfPresent([Lossy<Item>].self, forKey: .ipad)) ?? []).compactMap { $0.value?.url }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DeviceKeys.self)
        try container.encode(iphone, forKey: .iphone)
        try container.encode(ipad, forKey: .ipad)
    }
}

struct SourceApp: Codable, Hashable, Identifiable {
    var name: String
    var bundleIdentifier: String?
    var developerName: String?
    var subtitle: String?
    var localizedDescription: String?
    var iconURL: URL?
    var tintColor: String?
    var versions: [SourceAppVersion]?
    // Legacy flat fields
    var version: String?
    var versionDate: String?
    var downloadURL: URL?
    var size: Int64?
    var screenshots: SourceScreenshots?
    /// Older sources list screenshots here (as plain URLs; decoded leniently the same way).
    var screenshotURLs: SourceScreenshots?
    var category: Lenient<String>?
    /// Older sources give it here instead of per version.
    var minOSVersion: Lenient<String>?
    var appPermissions: SourceAppPermissions?
    /// Tells apart entries without a bundle ID that are otherwise identical. Set by `merging`; not in the source.
    var occurrence = 0

    private enum CodingKeys: String, CodingKey {
        case name, bundleIdentifier, developerName, subtitle, localizedDescription, iconURL, tintColor, versions,
             version, versionDate, downloadURL, size, screenshots, screenshotURLs, category, minOSVersion, appPermissions
    }

    /// Unique within a source once entries are merged (see `merging`). Entries without a bundle ID are never merged,
    /// so their download (and occurrence) tells them apart.
    var id: String {
        let name = name.trimmingCharacters(in: .whitespaces).lowercased()
        guard let bundleID = bundleIdentifier.nonEmpty?.trimmingCharacters(in: .whitespaces) else {
            return "\n" + name + "\n" + (latestDownloadURL?.absoluteString ?? "") + "\n\(occurrence)"
        }
        // Without a name, a bundle ID is weak evidence: one source gives several unrelated apps whose names it couldn't
        // read the same bundle ID. Keeping each variant apart at least separates what the source does tell apart.
        if name.isEmpty { return bundleID + "\n\n" + (localizedDescription.nonEmpty ?? "") }
        return bundleID + "\n" + name
    }

    /// The name to show and search: some sources leave it blank, so the bundle ID stands in.
    var displayName: String { name.nonEmpty ?? bundleIdentifier.nonEmpty ?? name }

    /// The build Get installs and the app's version, date and size describe: the first listed build with a download.
    /// Falls back to the legacy flat fields when no listed build has a download (or there are none), then to the first.
    var currentBuild: SourceAppVersion? {
        let builds = allBuilds
        return builds.first { $0.downloadURL != nil } ?? builds.first
    }

    /// Every build the app offers, in its listed order: its `versions`, plus the legacy flat fields as a build of their
    /// own when they're all it has, or the only download. Merging, Get and update checks all go by this list.
    var allBuilds: [SourceAppVersion] {
        let listed = versions ?? []
        let flat = SourceAppVersion(version: version, date: versionDate, downloadURL: downloadURL, size: size,
                                    minOSVersion: minOSVersion)
        if listed.isEmpty { return [flat] }
        if downloadURL != nil, !listed.contains(where: { $0.downloadURL != nil }) { return listed + [flat] }
        return listed
    }

    var latestVersion: String? { currentBuild?.version }
    /// The current build's version to show; see `SourceAppVersion.label`.
    var latestLabel: String? { currentBuild?.label }
    var latestBuild: String? { currentBuild?.buildVersion?.value.nonEmpty }
    var minimumOS: String? { (currentBuild?.minOSVersion?.value ?? minOSVersion?.value).nonEmpty }
    /// The subtitle, or failing that the first line of the description.
    var summary: String? {
        if let subtitle = subtitle.nonEmpty { return subtitle }
        let firstLine = localizedDescription?.split(whereSeparator: \.isNewline).first.map(String.init)
        return firstLine.nonEmpty
    }
    var latestDownloadURL: URL? { currentBuild?.downloadURL }
    var latestSize: Int64? { currentBuild?.size }

    /// Screenshots for this device, falling back to the others when a source only has one kind.
    func screenshotList(iPad: Bool) -> [URL] {
        let modern = screenshots.map { iPad ? ($0.ipad.isEmpty ? $0.iphone : $0.ipad) : ($0.iphone.isEmpty ? $0.ipad : $0.iphone) } ?? []
        return modern.isEmpty ? (screenshotURLs?.iphone ?? []) : modern
    }
}

extension SourceApp {
    /// When the latest version was released, if the source gives a readable date.
    var latestDate: Date? { SourceDate.parse(currentBuild?.date) }
    /// `latestDate` for display; see `SourceDate.text`.
    var latestDateText: String? { SourceDate.text(currentBuild?.date) }

    /// Folds entries that are the same app (same bundle ID and name, ignoring case) into one app whose versions are
    /// every build they list, newest first. Some sources list each version as its own app, hundreds of times over.
    /// Apps that only share a bundle ID stay apart: some sources reuse one for different apps.
    static func merging(_ apps: [SourceApp]) -> [SourceApp] {
        var index: [String: Int] = [:]
        var groups: [[SourceApp]] = []
        var unkeyed: [String: Int] = [:]
        for var app in apps {
            guard app.bundleIdentifier.nonEmpty != nil else {
                let key = app.id
                app.occurrence = unkeyed[key, default: 0]
                unkeyed[key, default: 0] += 1
                groups.append([app])
                continue
            }
            if let i = index[app.id] {
                groups[i].append(app)
            } else {
                index[app.id] = groups.count
                groups.append([app])
            }
        }
        return groups.map { $0.count == 1 ? $0[0] : merged($0) }
    }

    private static func merged(_ entries: [SourceApp]) -> SourceApp {
        // A description that differs between entries tells their builds apart ("Injected with Pro"): it becomes each
        // build's variant. One they all share stays the app's description.
        let variants = Set(entries.map(\.localizedDescription)).count > 1
        let builds = entries.enumerated().flatMap { order, entry in
            var versions = entry.allBuilds
            if variants {
                for i in versions.indices { versions[i].variant = entry.localizedDescription.nonEmpty }
            }
            return versions.map { (version: $0, date: SourceDate.parse($0.date), entry: order) }
        }
        let ordered: [(version: SourceAppVersion, date: Date?, entry: Int)]
        if entries.contains(where: { $0.versions?.isEmpty == false }) {
            // Version lists are in the order their source chose, which the spec makes authoritative; keep it.
            ordered = builds
        } else {
            // Only flat entries, which say nothing about order: newest first by date when every build has one,
            // otherwise by version number with unnumbered builds last. Ties keep the source's order.
            let byDate = builds.allSatisfy { $0.date != nil }
            ordered = builds.enumerated().sorted { a, b in
                if byDate {
                    if a.element.date != b.element.date { return a.element.date! > b.element.date! }
                } else {
                    switch (a.element.version.version.nonEmpty, b.element.version.version.nonEmpty) {
                    case let (x?, y?):
                        let order = SourceUpdates.compare(x, y)
                        if order != .orderedSame { return order == .orderedDescending }
                    case (.some, nil): return true
                    case (nil, .some): return false
                    case (nil, nil): break
                    }
                }
                return a.offset < b.offset
            }.map(\.element)
        }
        // Metadata comes from the entry that owns the build Get installs.
        let current = ordered.firstIndex { $0.version.downloadURL != nil } ?? 0
        var app = entries[ordered.isEmpty ? 0 : ordered[current].entry]
        app.versions = ordered.map(\.version)
        // The flat fields described one entry; the versions now describe them all.
        (app.version, app.versionDate, app.downloadURL, app.size) = (nil, nil, nil, nil)
        return app
    }
}

/// Signs, visible in the source itself, that it may list an app wrongly. Shown before downloading.
enum ListingWarning {
    /// No name: the source couldn't read it, and may have given the app another's bundle ID too.
    case unnamed
    /// Versions jump back and forth between separate lines over time: builds of different apps listed as one.
    case mixedVersions
}

extension SourceApp {
    var listingWarning: ListingWarning? {
        if mixesVersionLines { return .mixedVersions }
        return name.nonEmpty == nil ? .unnamed : nil
    }

    /// Whether, in date order, the major version drops at least 3 times and in at least 15% of steps. An app's own
    /// history rarely goes back a major version; parallel lines of different apps do it constantly.
    var mixesVersionLines: Bool {
        let dated = (versions ?? []).enumerated().compactMap { index, build -> (date: Date, index: Int, major: Int)? in
            guard let date = SourceDate.parse(build.date),
                  let major = build.version?.split(whereSeparator: { !$0.isNumber }).first.flatMap({ Int($0) }) else { return nil }
            return (date, index, major)
        }
        guard dated.count >= 4 else { return false }
        let ordered = dated.sorted { $0.date != $1.date ? $0.date < $1.date : $0.index > $1.index }
        let drops = zip(ordered, ordered.dropFirst()).filter { $1.major < $0.major }.count
        return drops >= 3 && Double(drops) >= 0.15 * Double(ordered.count - 1)
    }

    /// Details to paste into a report to the source's maintainers.
    func listingReport(sourceName: String?, sourceURL: URL?) -> String {
        let builds = (versions ?? allBuilds).prefix(12).map { build in
            [build.date.map { String($0.prefix(10)) }, build.version, build.variant, build.size?.formattedBytes, build.downloadURL?.lastPathComponent]
                .compactMap { $0 }.joined(separator: " · ")
        }
        return """
        App listed wrongly in source
        Source: \(sourceName ?? "Unknown") \(sourceURL?.absoluteString ?? "")
        Listed as: "\(name)" \(bundleIdentifier ?? "") \(localizedDescription.nonEmpty.map { "(\($0))" } ?? "")
        \(listingWarning == .mixedVersions ? "Versions switch between separate lines, as if several apps share this listing." : "The listing has no name.")
        Recent builds:
        \(builds.joined(separator: "\n"))
        """
    }
}

/// How a source's app list is ordered.
enum SourceSort: String, CaseIterable {
    case name, date

    static let settingKey = "sourceSort"
}

/// An app as one source lists it. All Apps shows every source's copy: the same app can come with different
/// changes from different sources.
struct SourceListing: Identifiable, Hashable {
    let source: SavedSource
    let app: SourceApp
    var id: String { source.id.uuidString + "\n" + app.id }
}

extension Array where Element == SourceListing {
    /// By name, or newest first with undated apps last; ties by name, then source.
    func sorted(by sort: SourceSort) -> [SourceListing] {
        map { (listing: $0, date: sort == .date ? $0.app.latestDate : nil) }
            .sorted { a, b in
                if a.date != b.date { return (a.date ?? .distantPast) > (b.date ?? .distantPast) }
                let byName = a.listing.app.displayName.localizedCaseInsensitiveCompare(b.listing.app.displayName)
                if byName != .orderedSame { return byName == .orderedAscending }
                return a.listing.source.name.localizedCaseInsensitiveCompare(b.listing.source.name) == .orderedAscending
            }
            .map(\.listing)
    }
}

/// Reads the dates sources use: ISO 8601 timestamps (`2024-05-01T12:00:00Z`, with or without fractional seconds,
/// any offset) or plain `2024-05-01` days. A timestamp without a time zone goes by the day. Parsed by hand: a
/// formatter costs tens of microseconds a date, which adds up to seconds for sources with thousands of apps.
enum SourceDate {
    static func parse(_ string: String?) -> Date? { parts(string)?.date }

    /// The instant, and whether the string had a time zone (without one, it names a calendar day).
    static func parseZoned(_ string: String?) -> (date: Date, zoned: Bool)? { parts(string) }

    /// The date for display. A plain day (or a time without a zone) is the source's calendar day, so it's shown in
    /// UTC, where it was read; otherwise "2025-05-01" would read as April 30 west of Greenwich.
    static func text(_ string: String?) -> String? {
        guard let (date, zoned) = parts(string) else { return nil }
        var style = Date.FormatStyle(date: .abbreviated, time: .omitted)
        if !zoned { style.timeZone = TimeZone(identifier: "UTC")! }
        return date.formatted(style)
    }

    private static let dash = UInt8(ascii: "-"), colon = UInt8(ascii: ":")

    /// The instant, and whether it had a zone. Anything that isn't a whole valid date, optionally followed by a valid
    /// time and zone, is nil rather than a guess.
    private static func parts(_ string: String?) -> (date: Date, zoned: Bool)? {
        guard let string else { return nil }
        let b = Array(string.trimmingCharacters(in: .whitespaces).utf8)
        guard b.count >= 10, b[4] == dash, b[7] == dash,
              let year = number(b[0..<4]), let month = number(b[5..<7]), let day = number(b[8..<10]),
              (1...12).contains(month), day >= 1, day <= daysIn(month, of: year) else { return nil }
        let midnight = Double(days(year, month, day)) * 86_400
        if b.count == 10 { return (Date(timeIntervalSince1970: midnight), false) }
        guard let (seconds, end) = clock(b) else { return nil }
        // A time without a zone goes by the day.
        if end == b.count { return (Date(timeIntervalSince1970: midnight), false) }
        var i = end
        if b[i] == UInt8(ascii: " "), i + 1 < b.count { i += 1 }
        guard let offset = zoneOffset(b, from: i) else { return nil }
        return (Date(timeIntervalSince1970: midnight + seconds - offset), true)
    }

    /// `THH:mm[:ss[.fff]]` after the day: seconds since midnight and where it ends.
    private static func clock(_ b: [UInt8]) -> (seconds: Double, end: Int)? {
        guard b.count >= 16, b[10] == UInt8(ascii: "T") || b[10] == UInt8(ascii: " "), b[13] == colon,
              let hour = number(b[11..<13]), let minute = number(b[14..<16]), hour < 24, minute < 60 else { return nil }
        var seconds = Double(hour * 3600 + minute * 60)
        var i = 16
        if b.count >= 19, b[16] == colon {
            guard let second = number(b[17..<19]), second < 61 else { return nil }
            seconds += Double(second)
            i = 19
            if i < b.count, b[i] == UInt8(ascii: ".") {
                i += 1
                let start = i
                var scale = 0.1
                while i < b.count, let digit = number(b[i..<i + 1]) { seconds += Double(digit) * scale; scale /= 10; i += 1 }
                guard i > start else { return nil }
            }
        }
        return (seconds, i)
    }

    /// `Z` or `±HH[[:]mm]` from `i` to the end, as seconds ahead of UTC.
    private static func zoneOffset(_ b: [UInt8], from i: Int) -> Double? {
        guard i < b.count else { return nil }
        if b[i] == UInt8(ascii: "Z") || b[i] == UInt8(ascii: "z") { return i + 1 == b.count ? 0 : nil }
        guard b[i] == UInt8(ascii: "+") || b[i] == dash else { return nil }
        let zone = Array(b[(i + 1)...])
        let digits: [UInt8]
        switch zone.count {
        case 2, 4: digits = zone
        case 5 where zone[2] == colon: digits = Array(zone[0..<2] + zone[3..<5])
        default: return nil
        }
        guard let hh = number(digits[0..<2][...]), hh < 24 else { return nil }
        let mm = digits.count == 4 ? number(digits[2..<4][...]) : 0
        guard let mm, mm < 60 else { return nil }
        let offset = Double(hh * 3600 + mm * 60)
        return b[i] == dash ? -offset : offset
    }

    private static func daysIn(_ month: Int, of year: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    private static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        guard !digits.isEmpty else { return nil }
        var n = 0
        for c in digits {
            guard c >= UInt8(ascii: "0"), c <= UInt8(ascii: "9") else { return nil }
            n = n * 10 + Int(c - UInt8(ascii: "0"))
        }
        return n
    }

    /// Days from 1970-01-01 to a proleptic Gregorian date.
    private static func days(_ year: Int, _ month: Int, _ day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yearOfEra = y - era * 400
        let dayOfYear = (153 * ((month + 9) % 12) + 2) / 5 + day - 1
        return era * 146_097 + yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear - 719_468
    }
}

struct SourceAppVersion: Codable, Hashable {
    var version: String?
    var date: String?
    var localizedDescription: String?
    var downloadURL: URL?
    var size: Int64?
    var buildVersion: Lenient<String>?
    var minOSVersion: Lenient<String>?
    /// The version as people know it, when `version` is something else: e.g. "1.4.1 (Reddit 2026.46.0)" for a tweaked
    /// app whose `version` is the app it's built on.
    var marketingVersion: String?
    /// Which variant of the app this build is, when a source lists several ("Injected with Pro"). Set when merging.
    var variant: String?

    /// The version to show: the marketing version when there is one.
    var label: String? { marketingVersion.nonEmpty ?? version.nonEmpty }

    init(version: String? = nil, date: String? = nil, localizedDescription: String? = nil, downloadURL: URL? = nil,
         size: Int64? = nil, buildVersion: Lenient<String>? = nil, minOSVersion: Lenient<String>? = nil,
         marketingVersion: String? = nil, variant: String? = nil) {
        self.marketingVersion = marketingVersion
        self.version = version
        self.date = date
        self.localizedDescription = localizedDescription
        self.downloadURL = downloadURL
        self.size = size
        self.buildVersion = buildVersion
        self.minOSVersion = minOSVersion
        self.variant = variant
    }

    private enum CodingKeys: String, CodingKey {
        case version, date, localizedDescription, downloadURL, size, buildVersion, minOSVersion, marketingVersion, variant
    }

    /// Never fails: one odd field (a size written as text, say) mustn't drop the version, or the app with it.
    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: CodingKeys.self) else { return }
        version = (try? c.decodeIfPresent(String.self, forKey: .version))
            ?? (try? c.decodeIfPresent(Double.self, forKey: .version)).map { String($0) }
        date = try? c.decodeIfPresent(String.self, forKey: .date)
        localizedDescription = try? c.decodeIfPresent(String.self, forKey: .localizedDescription)
        downloadURL = try? c.decodeIfPresent(URL.self, forKey: .downloadURL)
        size = (try? c.decodeIfPresent(Int64.self, forKey: .size))
            ?? (try? c.decodeIfPresent(String.self, forKey: .size)).flatMap { Int64($0) }
        buildVersion = try? c.decodeIfPresent(Lenient<String>.self, forKey: .buildVersion)
        minOSVersion = try? c.decodeIfPresent(Lenient<String>.self, forKey: .minOSVersion)
        marketingVersion = try? c.decodeIfPresent(String.self, forKey: .marketingVersion)
        variant = try? c.decodeIfPresent(String.self, forKey: .variant)
    }
}

/// A value that's nil instead of an error when it has an unexpected type, so an odd optional field doesn't drop
/// the app it belongs to.
struct Lenient<T: Codable & Hashable>: Codable, Hashable {
    var value: T?

    init(_ value: T?) { self.value = value }

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(T.self)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(value)
    }
}

/// What an app says it uses, in either form sources write it: entitlements as names or `{name}` objects, privacy as
/// a `{key: reason}` dictionary or `{name, usageDescription}` objects. Never fails to decode.
struct SourceAppPermissions: Codable, Hashable {
    struct Privacy: Codable, Hashable {
        var name: String
        var usageDescription: String?
    }

    var entitlements: [String] = []
    var privacy: [Privacy] = []

    var isEmpty: Bool { entitlements.isEmpty && privacy.isEmpty }

    private enum Keys: String, CodingKey { case entitlements, privacy }
    private struct Named: Decodable {
        let name: String?
        init(from decoder: Decoder) throws {
            if let string = try? decoder.singleValueContainer().decode(String.self) {
                name = string
            } else {
                name = try? decoder.container(keyedBy: Keys.self).decode(String.self, forKey: .name)
            }
        }
        enum Keys: String, CodingKey { case name }
    }

    init(entitlements: [String] = [], privacy: [Privacy] = []) {
        self.entitlements = entitlements
        self.privacy = privacy
    }

    init(from decoder: Decoder) throws {
        guard let c = try? decoder.container(keyedBy: Keys.self) else { return }
        entitlements = ((try? c.decodeIfPresent([Lossy<Named>].self, forKey: .entitlements)) ?? [])
            .compactMap { $0.value?.name }.filter { !$0.isEmpty }
        if let dictionary = try? c.decodeIfPresent([String: String].self, forKey: .privacy) {
            privacy = dictionary.map { Privacy(name: $0.key, usageDescription: $0.value) }.sorted { $0.name < $1.name }
        } else {
            privacy = ((try? c.decodeIfPresent([Lossy<Privacy>].self, forKey: .privacy)) ?? []).compactMap(\.value)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        try c.encode(entitlements, forKey: .entitlements)
        try c.encode(privacy, forKey: .privacy)
    }
}

extension SourceAppPermissions.Privacy {
    /// "NSCameraUsageDescription" reads as "Camera".
    var displayName: String {
        var name = name
        if name.hasPrefix("NS") { name.removeFirst(2) }
        for suffix in ["UsageDescription", "Description"] where name.hasSuffix(suffix) {
            name.removeLast(suffix.count)
            break
        }
        // "PhotoLibraryAdd" → "Photo Library Add"
        var words = ""
        for character in name {
            if character.isUppercase, let last = words.last, last.isLowercase { words.append(" ") }
            words.append(character)
        }
        return words.isEmpty ? self.name : words
    }
}

extension String {
    /// Nil for empty or blank text.
    var nonEmpty: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}

extension Optional where Wrapped == String {
    /// Nil for missing, empty or blank text: sources often send "" for fields they don't fill in.
    var nonEmpty: String? {
        guard let trimmed = self?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return self
    }
}

struct SavedSource: Codable, Identifiable, Hashable {
    var id = UUID()
    var url: URL
    var name: String
    var iconURL: URL?
    var dateAdded = Date()
}

/// Decodes a value or nil, so one bad element doesn't fail an array.
struct Lossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

extension Lossy: Encodable where T: Encodable {
    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }
}
