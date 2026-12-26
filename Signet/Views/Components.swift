import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let ipa = UTType(filenameExtension: "ipa") ?? .data
    static let mobileProvision = UTType(filenameExtension: "mobileprovision") ?? .data
    static let dylib = UTType(filenameExtension: "dylib") ?? .data
    static let framework = UTType(filenameExtension: "framework") ?? .folder
}

extension View {
    /// Trailing swipe with `primary` on the outer edge, the slot a full swipe triggers, and any other
    /// actions next to the row so they come first. Avoids `.destructive`: SwiftUI removes a destructive
    /// row immediately, before the confirmation can answer.
    func swipeToDelete<Actions: View>(
        _ title: LocalizedStringKey = "Delete",
        systemImage: String = "trash",
        primary: @escaping () -> Void,
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) -> some View {
        swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(action: primary) { Label(title, systemImage: systemImage) }
                .tint(.red)
            actions()
        }
    }

    /// Asks before a destructive action. Presented while `item` is non-nil.
    func destructiveConfirmation<Item>(
        item: Binding<Item?>,
        title: (Item) -> LocalizedStringKey,
        message: (Item) -> LocalizedStringKey,
        confirm: LocalizedStringKey = "Delete",
        cancel: LocalizedStringKey = "Cancel",
        perform: @escaping (Item) -> Void
    ) -> some View {
        alert(
            item.wrappedValue.map(title) ?? LocalizedStringKey(""),
            isPresented: Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } }),
            presenting: item.wrappedValue
        ) { value in
            Button(confirm, role: .destructive) { perform(value) }
            Button(cancel, role: .cancel) {}
        } message: { value in
            Text(message(value))
        }
    }

    /// A full-width primary action pinned above the content, with scroll-edge glass on iOS 26 and later.
    /// Hides the tab bar so the two don't stack.
    @ViewBuilder
    func bottomActionBar<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if #available(iOS 26, *) {
            toolbar(.hidden, for: .tabBar)
                .safeAreaBar(edge: .bottom) { content().padding(.horizontal).padding(.vertical, 8) }
        } else {
            toolbar(.hidden, for: .tabBar)
                .safeAreaInset(edge: .bottom) {
                    content().padding(.horizontal).padding(.vertical, 8).background(.bar)
                }
        }
    }

    @ViewBuilder
    func prominentAction() -> some View {
        if #available(iOS 26, *) {
            buttonStyle(.glassProminent).controlSize(.large)
        } else {
            buttonStyle(.borderedProminent).controlSize(.large)
        }
    }
}

/// Sheet toolbar buttons that use the system's glass icon buttons on iOS 26 and later.
struct SheetCloseButton: View {
    let action: () -> Void

    var body: some View {
        if #available(iOS 26, *) {
            Button(role: .close, action: action)
        } else {
            Button("Close", action: action)
        }
    }
}

struct SheetCancelButton: View {
    let action: () -> Void

    var body: some View {
        if #available(iOS 26, *) {
            Button(role: .cancel, action: action)
        } else {
            Button("Cancel", role: .cancel, action: action)
        }
    }
}

struct AppIcon: View {
    let url: URL?
    private let baseSize: CGFloat
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    init(url: URL?, size: CGFloat = 52) {
        self.url = url
        baseSize = size
    }

    private var size: CGFloat { baseSize * scale }

    var body: some View {
        Group {
            // Library icons can come from a backup; check the header before decoding.
            if let url, IconImage.acceptableWidth(of: url) != nil, let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image).resizable()
            } else {
                ZStack {
                    Rectangle().fill(.quaternary)
                    Image(systemName: "app.dashed").resizable().scaledToFit()
                        .frame(width: size * 0.45).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous).stroke(.quaternary, lineWidth: 0.5))
    }
}

struct RemoteIcon: View {
    let url: URL?
    private let baseSize: CGFloat
    @ScaledMetric(relativeTo: .body) private var scale: CGFloat = 1

    init(url: URL?, size: CGFloat = 52) {
        self.url = url
        baseSize = size
    }

    private var size: CGFloat { baseSize * scale }

    var body: some View {
        // Source artwork follows the same rule as sources and downloads: http over https unless Allow HTTP is on.
        AsyncImage(url: DownloadPolicy.displayURL(url)) { image in
            image.resizable()
        } placeholder: {
            ZStack {
                Rectangle().fill(.quaternary)
                Image(systemName: "app.dashed").foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.225, style: .continuous))
    }
}

struct AppRow: View {
    let app: LibraryApp

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(url: app.iconURL)
            VStack(alignment: .leading, spacing: 2) {
                Text(app.name).lineLimit(1)
                Text("\(app.version) · \(app.bundleID)")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 6) {
                    if app.kind == .signed, let cert = app.certificateName {
                        HStack(spacing: 3) {
                            Image(systemName: "checkmark.seal.fill").foregroundStyle(.green)
                            Text("\(cert) ·")
                        }
                    }
                    Text(app.size.formattedBytes)
                }
                .font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

/// A Settings-app style row icon: a white symbol on a coloured rounded square.
struct SettingsIcon: View {
    let systemImage: String
    let color: Color
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 30

    init(_ systemImage: String, color: Color) {
        self.systemImage = systemImage
        self.color = color
    }

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: size * 0.53, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(color, in: RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
            .accessibilityHidden(true)
    }
}

extension View {
    /// Hides a navigation link's chevron where the row already has its own action, like App Store lists.
    @ViewBuilder
    func hidesNavigationIndicator() -> some View {
        if #available(iOS 26, *) {
            navigationLinkIndicatorVisibility(.hidden)
        } else {
            self
        }
    }
}

/// Keep the original button's footprint, including its width at larger text sizes.
struct DownloadControl<Idle: View>: View {
    let download: LibraryStore.Download?
    @ViewBuilder var idle: () -> Idle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let transition: AnyTransition = reduceMotion ? .opacity : .scale(scale: 0.65).combined(with: .opacity)
        ZStack {
            if let download {
                idle().hidden()
                DownloadRing(download: download).transition(transition)
            } else {
                idle().transition(transition)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: download?.id)
    }
}

struct DownloadButton: View {
    let title: LocalizedStringKey
    let label: LocalizedStringKey
    let url: URL?
    let action: () -> Void
    @Environment(LibraryStore.self) private var library

    var body: some View {
        DownloadControl(download: url.flatMap { library.download(for: $0) }) {
            Button(action: action) {
                Text(title)
                    .font(.subheadline.bold())
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(.quaternary, in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(label)
            .disabled(url == nil)
        }
        .fixedSize()
    }
}

private extension LibraryStore.Download {
    var status: Text {
        switch phase {
        case .starting: Text("Starting…")
        case .downloading: Text("Downloading…")
        case .pausing, .paused: Text("Paused")
        case .importing: Text("Importing…")
        case .done: Text("In Library")
        }
    }

    var detail: Text {
        if phase == .paused, resumeData == nil, received > 0 {
            return Text("Paused · Restarts on resume")
        }
        if isPaused, let progress {
            return Text("Paused · \(progress, format: .percent.precision(.fractionLength(0)))")
        }
        guard phase == .downloading else { return status }
        if let progress {
            return Text("\(progress, format: .percent.precision(.fractionLength(0))) · \(received.formattedBytes) of \(expected.formattedBytes)")
        }
        return Text("Downloading… \(received.formattedBytes)")
    }

    var speed: String? {
        guard let bytesPerSecond else { return nil }
        return String(localized: "\(bytesPerSecond.formattedBytes)/s")
    }

    var remaining: String? {
        guard let secondsRemaining else { return nil }
        let time = Duration.seconds(secondsRemaining).formatted(
            .units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 1)
        )
        return String(localized: "\(time) left")
    }

    var spokenDetail: Text {
        guard let speed else { return detail }
        if let remaining { return Text("\(detail), \(speed), \(remaining)") }
        return Text("\(detail), \(speed)")
    }
}

private struct DownloadRing: View {
    let download: LibraryStore.Download
    @Environment(LibraryStore.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 26

    var body: some View {
        ZStack {
            if download.canCancel {
                Button { library.cancel(download) } label: {
                    ZStack {
                        Circle().stroke(.quaternary, lineWidth: 2.5)
                        if let progress = download.progress {
                            Circle().trim(from: 0, to: progress)
                                .stroke(.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(reduceMotion ? nil : .linear(duration: 0.14), value: progress)
                        } else if download.isPaused {
                            Circle().stroke(.tint, style: StrokeStyle(lineWidth: 2.5, dash: [4, 4]))
                        } else {
                            WaitingArc()
                        }
                        RoundedRectangle(cornerRadius: 2).fill(.tint).frame(width: 8, height: 8)
                    }
                    .frame(width: diameter, height: diameter)
                    .overlay(alignment: .bottomTrailing) {
                        if download.isPaused {
                            Image(systemName: "pause.circle.fill")
                                .font(.system(size: 15))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .orange)
                                .offset(x: 4, y: 4)
                        }
                    }
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel download of \(download.name)")
                .accessibilityValue(download.spokenDetail)
                .accessibilityAddTraits(.updatesFrequently)
                .accessibilityHint("Double-tap to cancel")
            } else {
                ZStack {
                    if download.phase == .done {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: diameter + 1))
                            .foregroundStyle(.green)
                            .transition(reduceMotion ? .opacity : .scale.combined(with: .opacity))
                    } else {
                        Circle().stroke(.quaternary, lineWidth: 2.5)
                        WaitingArc()
                        Image(systemName: "tray.and.arrow.down.fill")
                            .font(.system(size: diameter * 0.5))
                            .foregroundStyle(.tint)
                    }
                }
                .frame(width: diameter, height: diameter)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(download.name))
                .accessibilityValue(download.status)
            }
        }
        .frame(width: 44, height: 44)
        .animation(.easeInOut(duration: 0.2), value: download.phase)
    }

    private var diameter: CGFloat { min(size, 36) }
}

private struct WaitingArc: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotating = false

    var body: some View {
        if reduceMotion {
            Circle().stroke(.tint, style: StrokeStyle(lineWidth: 2.5, dash: [4, 4]))
        } else {
            Circle().trim(from: 0, to: 0.32)
                .stroke(.tint, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(rotating ? 270 : -90))
                .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: rotating)
                .onAppear { rotating = true }
                .onDisappear { rotating = false }
        }
    }
}

/// Library downloads include the name. On the repository page it's already shown above the control.
struct DownloadProgressRow: View {
    let download: LibraryStore.Download
    var showName = false
    @Environment(LibraryStore.self) private var library
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                if showName { Text(download.name) }
                details
                    .monospacedDigit()
                    .font(showName ? .footnote : .subheadline)
                    .foregroundStyle(showName ? .secondary : .primary)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: download.phase)
            }
            .lineLimit(1)
            .accessibilityHidden(true)
            Spacer(minLength: 4)
            if download.canCancel {
                Button {
                    if download.isPaused { library.resume(download) } else { library.pause(download) }
                } label: {
                    Image(systemName: download.isPaused ? "play.fill" : "pause.fill")
                        .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: download.isPaused)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(download.isPaused ? "Resume \(download.name)" : "Pause \(download.name)")
                .disabled(download.phase == .pausing)
            }
            DownloadRing(download: download)
        }
    }

    private var details: some View {
        ViewThatFits(in: .horizontal) {
            if let speed = download.speed {
                if let progress = download.progress {
                    let percent = progress.formatted(.percent.precision(.fractionLength(0)))
                    if let remaining = download.remaining {
                        Text("\(percent) · \(speed) · \(remaining)")
                    }
                    Text("\(percent) · \(speed)")
                } else {
                    Text("\(download.received.formattedBytes) · \(speed)")
                }
            }
            download.detail
            if !download.isPaused, let progress = download.progress {
                Text(progress, format: .percent.precision(.fractionLength(0)))
            } else {
                download.status
            }
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.15), in: Capsule())
            .foregroundStyle(color)
    }
}

/// A label and a value. The label is translated; the value is shown as it is.
struct LabeledText: View {
    let title: LocalizedStringKey
    let value: String

    init(_ title: LocalizedStringKey, _ value: String) {
        self.title = title
        self.value = value
    }

    /// Label and value on one line when they fit; otherwise the value goes on its own leading-aligned
    /// lines below, like Settings → General → About, instead of wrapping ragged against the trailing edge.
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 16) {
                Text(title)
                Spacer(minLength: 0)
                Text(value).foregroundStyle(.secondary).lineLimit(1)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(value).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }
}

/// Copies a picked file into temp storage so it survives after security-scoped access ends.
func copyPickedFile(_ url: URL) throws -> URL {
    // The copying picker already put the file in Signet's temp folder; another copy would only use space.
    if url.standardizedFileURL.path.hasPrefix(Paths.temp.standardizedFileURL.path + "/") { return url }
    let accessing = url.startAccessingSecurityScopedResource()
    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
    let folder = try Paths.newTempDirectory()
    let destination = folder.appendingPathComponent(url.lastPathComponent)
    try FileManager.default.copyItem(at: url, to: destination)
    return destination
}

// MARK: - File picking

extension View {
    /// Like `fileImporter`, but iOS hands over a copy of each picked file instead of access to the original.
    ///
    /// The copy is placed in the app's own storage, so it works even when the app's bundle ID doesn't match its
    /// signing profile. In that case iOS refuses the access token `fileImporter` relies on, and picking does nothing.
    func copyingFileImporter(isPresented: Binding<Bool>, allowedContentTypes: [UTType],
                             allowsMultipleSelection: Bool = false,
                             onPick: @escaping ([URL]) -> Void) -> some View {
        sheet(isPresented: isPresented) {
            CopyingDocumentPicker(types: allowedContentTypes, allowsMultipleSelection: allowsMultipleSelection) { urls in
                isPresented.wrappedValue = false
                if !urls.isEmpty { onPick(urls) }
            }
            .ignoresSafeArea()
        }
    }
}

private struct CopyingDocumentPicker: UIViewControllerRepresentable {
    let types: [UTType]
    let allowsMultipleSelection: Bool
    let onFinish: ([URL]) -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = allowsMultipleSelection
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish: onFinish) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onFinish: ([URL]) -> Void
        init(onFinish: @escaping ([URL]) -> Void) { self.onFinish = onFinish }

        /// iOS leaves its copies in a folder Signet never clears, so move them into Signet's temp folder,
        /// which is emptied at launch.
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onFinish(urls.map { url in
                guard let folder = try? Paths.newTempDirectory() else { return url }
                let destination = folder.appendingPathComponent(url.lastPathComponent)
                return (try? FileManager.default.moveItem(at: url, to: destination)) != nil ? destination : url
            })
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            onFinish([])
        }
    }
}

extension URL {
    /// http or https. Links from sources are only opened if they're web pages.
    var isWebLink: Bool { ["http", "https"].contains(scheme?.lowercased() ?? "") }
}

extension Color {
    /// A colour from a source's `#RRGGBB` (or `RRGGBB`) tint. Nil for anything else.
    init?(hex: String?) {
        guard var text = hex?.trimmingCharacters(in: .whitespaces) else { return nil }
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(red: Double((value >> 16) & 0xff) / 255, green: Double((value >> 8) & 0xff) / 255,
                  blue: Double(value & 0xff) / 255)
    }
}
