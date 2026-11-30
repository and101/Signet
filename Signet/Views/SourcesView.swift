import SwiftUI

struct SourcesView: View {
    @Environment(SourceStore.self) private var store
    @Environment(GitHubStore.self) private var github
    @Environment(LibraryStore.self) private var library
    @State private var showAdd = false
    @State private var showAddRepo = false
    @State private var urlText = ""
    @State private var repoText = ""
    @State private var adding = false
    @State private var error: String?
    @State private var sourceToDelete: SavedSource?
    @State private var repoToDelete: TrackedRepo?

    var body: some View {
        NavigationStack {
            List {
                if !store.sources.isEmpty {
                    Section {
                        NavigationLink {
                            SourceAppsView(title: "All Apps", sourceIDs: nil)
                        } label: {
                            Label("All Apps", systemImage: "square.grid.2x2")
                        }
                    }
                }
                Section {
                    ForEach(store.sources) { source in
                        NavigationLink {
                            SourceAppsView(title: source.name, sourceIDs: [source.id])
                        } label: {
                            HStack(spacing: 12) {
                                RemoteIcon(url: store.repositories[source.id]?.iconURL ?? source.iconURL, size: 40)
                                VStack(alignment: .leading) {
                                    Text(source.name)
                                    if let error = store.errors[source.id] {
                                        Text(error).font(.footnote).foregroundStyle(.red)
                                    } else {
                                        Text(source.url.host ?? source.url.absoluteString).font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if store.loading.contains(source.id) {
                                    ProgressView()
                                } else if let count = store.repositories[source.id]?.apps.count {
                                    Text("\(count)").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeToDelete {
                            sourceToDelete = source
                        } actions: {
                            Button { UIPasteboard.general.url = source.url } label: {
                                Label("Copy URL", systemImage: "doc.on.doc")
                            }
                            .tint(.gray)
                        }
                        .contextMenu {
                            Button { UIPasteboard.general.url = source.url } label: { Label("Copy URL", systemImage: "doc.on.doc") }
                        }
                    }
                } header: {
                    if !github.repos.isEmpty && !store.sources.isEmpty { Text("Sources") }
                }

                if !github.repos.isEmpty {
                    Section {
                        ForEach(github.repos) { repo in
                            NavigationLink {
                                GitHubRepoView(repoID: repo.id)
                            } label: {
                                GitHubRepoRow(repo: repo)
                            }
                            .swipeToDelete { repoToDelete = repo }
                            .contextMenu {
                                Button { UIPasteboard.general.url = repo.webURL } label: { Label("Copy URL", systemImage: "doc.on.doc") }
                            }
                        }
                    } header: {
                        Text("GitHub Releases")
                    } footer: {
                        Text("Checked when you open Signet. New releases appear in Library. Pull to check now.")
                    }
                }
            }
            .overlay {
                if store.sources.isEmpty && github.repos.isEmpty {
                    ContentUnavailableView {
                        Label("No Sources", systemImage: "globe")
                    } description: {
                        Text("Add an AltStore source or a GitHub repo.")
                    } actions: {
                        Button("Add Source") { showAdd = true }
                        Button("Track GitHub Repo") { showAddRepo = true }
                    }
                }
            }
            .destructiveConfirmation(
                item: $repoToDelete,
                title: { "Stop Tracking \($0.fullName)?" },
                message: { _ in "Apps you've already downloaded stay in your library." },
                confirm: "Stop Tracking",
                perform: { github.delete($0.id) }
            )
            .destructiveConfirmation(
                item: $sourceToDelete,
                title: { "Delete \($0.name)?" },
                message: { _ in "Apps you've already downloaded stay in your library." },
                perform: { store.delete($0.id) }
            )
            .navigationTitle("Sources")
            .refreshable {
                async let sources: Void = store.refreshAll()
                async let repos: Void = github.refreshAll(force: true, library: library)
                _ = await (sources, repos)
            }
            .task { if store.repositories.isEmpty { await store.refreshAll() } }
            .toolbar {
                if adding {
                    ProgressView()
                } else {
                    Menu {
                        Button { showAdd = true } label: { Label("Add Source", systemImage: "globe") }
                        Button { showAddRepo = true } label: { Label("Track GitHub Repo", systemImage: "shippingbox") }
                    } label: {
                        Label("Add", systemImage: "plus")
                    }
                }
            }
            .alert("Track GitHub Repo", isPresented: $showAddRepo) {
                TextField("owner/repo or github.com link", text: $repoText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Track") {
                    let text = repoText
                    repoText = ""
                    Task {
                        adding = true
                        defer { adding = false }
                        do { try await github.add(text) } catch { self.error = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) { repoText = "" }
            } message: {
                Text("Get new releases that include an IPA.")
            }
            .alert("Add Source", isPresented: $showAdd) {
                TextField("https://example.com/source.json", text: $urlText)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                Button("Add") {
                    let text = urlText
                    urlText = ""
                    Task {
                        adding = true
                        defer { adding = false }
                        do { try await store.add(text) } catch { self.error = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) { urlText = "" }
            }
            .alert("Couldn't Add", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }
}

struct SourceAppsView: View {
    let title: String
    let sourceIDs: Set<UUID>?

    @Environment(SourceStore.self) private var store
    @Environment(LibraryStore.self) private var library
    @State private var search = ""
    @AppStorage(SourceSort.settingKey) private var sort = SourceSort.name
    /// Worked out only when the sources, search or sort change: big sources have thousands of apps, too many to
    /// filter and sort on every redraw. Nil until the first pass.
    @State private var listings: [SourceListing]?

    private struct ListingsInput: Equatable {
        let revision: Int
        let search: String
        let sort: SourceSort
    }

    private var apps: [SourceListing] { listings ?? [] }

    /// All Apps can list the same app from several sources, so rows say which source each is from.
    private var showsSources: Bool { sourceIDs.map { $0.count > 1 } ?? true }

    private func makeListings() -> [SourceListing] {
        store.sources
            .filter { sourceIDs?.contains($0.id) ?? true }
            .flatMap { source in (store.repositories[source.id]?.apps ?? []).map { SourceListing(source: source, app: $0) } }
            .filter { search.isEmpty || $0.app.displayName.localizedCaseInsensitiveContains(search)
                || ($0.app.developerName ?? "").localizedCaseInsensitiveContains(search)
                || ($0.app.bundleIdentifier ?? "").localizedCaseInsensitiveContains(search) }
            .sorted(by: sort)
    }

    /// The source's own page (news, featured apps) when showing a single source and not searching.
    private var repository: SourceRepository? {
        guard search.isEmpty, let ids = sourceIDs, ids.count == 1, let id = ids.first else { return nil }
        return store.repositories[id]
    }

    var body: some View {
        List {
            if let repository {
                if let about = repository.subtitle ?? repository.description {
                    Section {
                        Text(about).font(.callout).foregroundStyle(.secondary)
                        if let website = repository.website, website.isWebLink { Link("Website", destination: website) }
                    }
                }
                if !repository.news.isEmpty {
                    Section("News") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 12) {
                                ForEach(repository.news) { item in
                                    NewsCard(item: item, app: repository.app(forNews: item),
                                             source: store.sources.first { sourceIDs?.contains($0.id) == true },
                                             fallbackTint: Color(hex: repository.tintColor))
                                }
                            }
                            .padding(.horizontal)
                            .scrollTargetLayout()
                        }
                        .scrollTargetBehavior(.viewAligned)
                        .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                    }
                }
                // With a single app, Featured would only repeat the list below.
                let featured = repository.featured
                if apps.count > 1, !featured.isEmpty, let source = store.sources.first(where: { sourceIDs?.contains($0.id) == true }) {
                    Section("Featured") {
                        ForEach(featured) { app in appRow(SourceListing(source: source, app: app)) }
                    }
                }
            }
            Section(repository == nil ? "" : "All Apps") {
                ForEach(apps) { listing in appRow(listing) }
            }
        }
        .tint(repository.flatMap { Color(hex: $0.tintColor) } ?? .accentColor)
        .overlay {
            if listings?.isEmpty == true { ContentUnavailableView.search(text: search) }
        }
        .searchable(text: $search)
        .task(id: ListingsInput(revision: store.revision, search: search, sort: sort)) {
            // Wait for a pause in typing; a new keystroke cancels this pass.
            if listings != nil, !search.isEmpty {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
            }
            listings = makeListings()
        }
        .navigationTitle(title)
        .toolbar {
            Menu {
                Picker("Sort By", selection: $sort) {
                    Text("Name").tag(SourceSort.name)
                    Text("Date").tag(SourceSort.date)
                }
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
        }
    }
}

extension SourceAppsView {
    private func appRow(_ listing: SourceListing) -> some View {
        let app = listing.app
        return NavigationLink {
            SourceAppDetailView(app: app, source: listing.source)
        } label: {
            HStack(spacing: 12) {
                RemoteIcon(url: app.iconURL, size: 48)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(app.displayName).lineLimit(1)
                        if app.listingWarning != nil {
                            Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                                .accessibilityLabel("May be listed wrongly")
                        }
                    }
                    Text(app.summary ?? app.developerName.nonEmpty ?? app.bundleIdentifier ?? "")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    if let detail = rowDetail(listing) {
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                GetButton(app: app, source: listing.source)
            }
        }
        .hidesNavigationIndicator()
    }

    /// The latest version, its date, and the source when listing several.
    private func rowDetail(_ listing: SourceListing) -> String? {
        let app = listing.app
        let date = app.latestDateText
        let parts = [app.latestLabel, date, showsSources ? listing.source.name : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// A source's news item: an image with its title, opening the app it's about or its link.
private struct NewsCard: View {
    let item: SourceNews
    let app: SourceApp?
    let source: SavedSource?
    let fallbackTint: Color?
    @Environment(\.openURL) private var openURL

    private var tint: Color { Color(hex: item.tintColor) ?? fallbackTint ?? .accentColor }

    var body: some View {
        Group {
            if let app {
                NavigationLink { SourceAppDetailView(app: app, source: source) } label: { card }
            } else if let url = item.url, url.isWebLink {
                Button { openURL(url) } label: { card }
            } else {
                card
            }
        }
        .buttonStyle(.plain)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let image = item.imageURL {
                AsyncImage(url: DownloadPolicy.displayURL(image)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    tint.opacity(0.3)
                }
                .frame(width: 280, height: 140)
                .clipped()
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).font(.headline).foregroundStyle(.white).lineLimit(2)
                if let caption = item.caption {
                    Text(caption).font(.footnote).foregroundStyle(.white.opacity(0.85)).lineLimit(3)
                }
            }
            .padding(12)
            .frame(width: 280, alignment: .leading)
            .frame(minHeight: 70, alignment: .topLeading)
        }
        .background(tint)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

struct GetButton: View {
    let app: SourceApp
    /// Recorded with the download, so its updates come from this source app.
    let source: SavedSource?
    @Environment(LibraryStore.self) private var library

    var body: some View {
        if let url = app.latestDownloadURL, let download = library.download(for: url) {
            DownloadRing(download: download)
                .frame(minWidth: 56)
        } else {
            Button("Get") {
                if let url = app.latestDownloadURL {
                    library.download(from: url, name: "\(app.displayName) \(app.latestLabel ?? "")",
                                     origin: source.map { SourceOrigin(sourceID: $0.id, app: app, build: app.currentBuild) })
                }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .font(.subheadline.bold())
            .disabled(app.latestDownloadURL == nil)
        }
    }
}

struct SourceAppDetailView: View {
    let app: SourceApp
    let source: SavedSource?
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Briefly true after Copy Details, to show it worked.
    @State private var copied = false

    private var versions: [SourceAppVersion] { app.versions ?? [] }

    /// The latest version's notes, unless they only repeat the description.
    private var whatsNew: String? {
        guard let notes = app.currentBuild?.localizedDescription.nonEmpty,
              notes != app.localizedDescription.nonEmpty else { return nil }
        return notes
    }

    var body: some View {
        List {
            Section {
                HStack(spacing: 14) {
                    RemoteIcon(url: app.iconURL, size: 80)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(app.displayName).font(.title3.bold())
                        if let summary = app.subtitle.nonEmpty ?? app.developerName.nonEmpty {
                            Text(summary).foregroundStyle(.secondary).lineLimit(2)
                        }
                        GetButton(app: app, source: source)
                    }
                }
            }
            if let warning = app.listingWarning {
                Section {
                    Label {
                        switch warning {
                        case .mixedVersions:
                            Text("Versions here jump between separate lines, so this may be several apps listed as one. Check what you download, and let the source's maintainers know.")
                        case .unnamed:
                            Text("The source lists this app without a name, so it may be a different app than it seems. Let the source's maintainers know.")
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.subheadline)
                    Button {
                        UIPasteboard.general.string = app.listingReport(sourceName: source?.name, sourceURL: source?.url)
                        copied = true
                    } label: {
                        Label(copied ? "Copied" : "Copy Details", systemImage: copied ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .sensoryFeedback(.success, trigger: copied) { _, now in now }
                    .task(id: copied) {
                        guard copied else { return }
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
            }
            let screenshots = app.screenshotList(iPad: sizeClass == .regular)
            if !screenshots.isEmpty {
                Section("Screenshots") {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 10) {
                            ForEach(screenshots, id: \.self) { url in
                                AsyncImage(url: DownloadPolicy.displayURL(url)) { image in
                                    image.resizable().scaledToFit()
                                } placeholder: {
                                    RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.quaternary)
                                        .aspectRatio(9 / 19.5, contentMode: .fit)
                                }
                                .frame(height: 360)
                                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            }
                        }
                        .padding(.horizontal)
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                }
            }
            if let whatsNew {
                Section("What's New") {
                    VStack(alignment: .leading, spacing: 4) {
                        if let caption = [app.latestLabel, app.latestDateText]
                            .compactMap({ $0 }).joined(separator: " · ").nonEmpty {
                            Text(caption).font(.footnote).foregroundStyle(.secondary)
                        }
                        Text(whatsNew)
                    }
                }
            }
            if let description = app.localizedDescription.nonEmpty {
                Section("Description") { Text(description) }
            }
            Section("Information") {
                if let sourceName = source?.name.nonEmpty { LabeledText("Source", sourceName) }
                if let developer = app.developerName.nonEmpty { LabeledText("Developer", developer) }
                if let marketing = app.currentBuild?.marketingVersion.nonEmpty {
                    LabeledText("Version", marketing)
                } else if let version = app.latestVersion.nonEmpty {
                    LabeledText("Version", app.latestBuild.map { "\(version) (\($0))" } ?? version)
                }
                if let date = app.latestDateText { LabeledText("Updated", date) }
                if let size = app.latestSize { LabeledText("Size", size.formattedBytes) }
                if let category = app.category?.value.nonEmpty { LabeledText("Category", category.capitalized) }
                if let minimum = app.minimumOS { LabeledText("Requires", "iOS \(minimum)") }
                if let id = app.bundleIdentifier { LabeledText("Bundle ID", id) }
            }
            if let permissions = app.appPermissions, !permissions.isEmpty {
                Section("Permissions") {
                    ForEach(permissions.privacy, id: \.self) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.displayName)
                            if let reason = item.usageDescription.nonEmpty {
                                Text(reason).font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !permissions.entitlements.isEmpty {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Entitlements")
                            Text(permissions.entitlements.joined(separator: "\n"))
                                .font(.footnote.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
            }
            if versions.count > 1 {
                Section {
                    NavigationLink {
                        VersionHistoryView(app: app, source: source)
                    } label: {
                        LabeledContent("Version History", value: "\(versions.count)")
                    }
                }
            }
        }
        .navigationTitle(app.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .tint(Color(hex: app.tintColor) ?? .accentColor)
    }
}

/// Every version a source lists for an app, newest first, each with its own download.
private struct VersionHistoryView: View {
    let app: SourceApp
    let source: SavedSource?

    var body: some View {
        List {
            ForEach(Array((app.versions ?? []).enumerated()), id: \.offset) { _, version in
                VersionRow(app: app, version: version, source: source)
            }
        }
        .navigationTitle("Version History")
        .navigationBarTitleDisplayMode(.inline)
        .tint(Color(hex: app.tintColor) ?? .accentColor)
    }
}

private struct VersionRow: View {
    let app: SourceApp
    let version: SourceAppVersion
    let source: SavedSource?
    @Environment(LibraryStore.self) private var library

    /// The version as shown. Without a marketing version, the build number is added: two builds can share a version.
    private var title: String {
        if let marketing = version.marketingVersion.nonEmpty { return marketing }
        let number = version.version.nonEmpty ?? String(localized: "Unknown")
        return version.buildVersion?.value.nonEmpty.map { "\(number) (\($0))" } ?? number
    }

    /// Date and size, e.g. "Nov 25, 2026 · 210 MB".
    private var details: String? {
        let date = SourceDate.text(version.date) ?? version.date.nonEmpty.map { String($0.prefix(10)) }
        return [date, version.size?.formattedBytes].compactMap { $0 }.joined(separator: " · ").nonEmpty
    }

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                if let variant = version.variant { Text(variant).font(.subheadline).foregroundStyle(.secondary) }
                if let details { Text(details).font(.footnote).foregroundStyle(.secondary) }
                if let notes = version.localizedDescription.nonEmpty {
                    Text(notes).font(.footnote).foregroundStyle(.secondary).padding(.top, 2)
                }
            }
            Spacer()
            if let url = version.downloadURL, let download = library.download(for: url) {
                DownloadRing(download: download)
            } else if let url = version.downloadURL {
                Button {
                    library.download(from: url, name: "\(app.displayName) \(version.label ?? "")",
                                     origin: source.map { SourceOrigin(sourceID: $0.id, app: app, build: version) })
                } label: {
                    Label("Download", systemImage: "arrow.down.circle").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
            }
        }
    }
}
