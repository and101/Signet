import Foundation

/// Everything in a folder, listed from the directories alone. `FileManager.enumerator` makes a URL and looks up
/// attributes for each item, which takes many times longer in an app with tens of thousands of files.
struct FolderListing {
    enum Kind { case file, folder, link, other }

    struct Item {
        /// Relative to the folder, e.g. `PlugIns/Share.appex/Info.plist`.
        let path: String
        let kind: Kind

        // Slashes are looked for byte by byte: one with a combining accent after it isn't the character "/".
        var name: Substring { Self.lastComponent(of: path[...]) }
        var pathExtension: String {
            // `name.ext`, as URL sees it: a leading dot doesn't start an extension.
            guard let dot = name.lastIndex(of: "."), dot > name.startIndex else { return "" }
            return String(name[name.index(after: dot)...])
        }
        /// The name of the folder it's in, or an empty string at the top level.
        var parentName: Substring {
            guard let slash = path.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
            return Self.lastComponent(of: path[..<slash])
        }

        private static func lastComponent(of path: Substring) -> Substring {
            path[(path.utf8.lastIndex(of: UInt8(ascii: "/")).map(path.utf8.index(after:)) ?? path.startIndex)...]
        }
    }

    let root: URL
    /// A folder comes before its contents. Links aren't followed.
    private(set) var items: [Item] = []
    /// False if some folder couldn't be read, so items may be missing.
    private(set) var isComplete = true

    init(of root: URL) {
        self.root = root
        add("")
    }

    func url(_ item: Item) -> URL {
        root.appendingPathComponent(item.path, isDirectory: item.kind == .folder)
    }

    private mutating func add(_ folder: String) {
        let path = folder.isEmpty ? root.path : root.path + "/" + folder
        guard let directory = opendir(path) else {
            isComplete = false
            return
        }
        var subfolders: [String] = []
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            defer { errno = 0 }
            if name == "." || name == ".." { continue }
            let item = folder.isEmpty ? name : folder + "/" + name
            let kind = Self.kind(entry.pointee.d_type, path: path + "/" + name)
            items.append(Item(path: item, kind: kind))
            if kind == .folder { subfolders.append(item) }
        }
        if errno != 0 { isComplete = false }
        closedir(directory)
        for subfolder in subfolders { add(subfolder) }
    }

    private static func kind(_ type: UInt8, path: String) -> Kind {
        switch Int32(type) {
        case DT_REG: return .file
        case DT_DIR: return .folder
        case DT_LNK: return .link
        case DT_UNKNOWN: // some file systems don't say
            var status = stat()
            guard lstat(path, &status) == 0 else { return .other }
            switch status.st_mode & S_IFMT {
            case S_IFREG: return .file
            case S_IFDIR: return .folder
            case S_IFLNK: return .link
            default: return .other
            }
        default: return .other
        }
    }
}
