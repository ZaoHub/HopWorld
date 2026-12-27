import Foundation

struct ApplicationPickerEntry: Identifiable, Equatable, Sendable {
    let url: URL
    let name: String
    let bundleIdentifier: String
    var id: String { url.path }

    func matches(_ query: String) -> Bool {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let fields = [name, url.deletingPathExtension().lastPathComponent, bundleIdentifier, url.path]
        return terms.allSatisfy { term in fields.contains { $0.localizedStandardContains(term) } }
    }

    static func installed(at url: URL) -> Self? {
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              let application = try? ProxyApplication(url: url), application.isBundle else { return nil }
        let path = application.path
        let display = FileManager.default.displayName(atPath: path)
        return Self(url: URL(fileURLWithPath: path),
                    name: display.hasSuffix(".app") ? String(display.dropLast(4)) : display,
                    bundleIdentifier: Bundle(path: path)?.bundleIdentifier ?? "")
    }

    /// Read the list on demand, off the UI thread. Include vendor folders and Utilities,
    /// without listing nested helpers from within an application bundle.
    static func installed(in directories: [URL], including extras: [URL]) async -> [Self] {
        var entries: [String: Self] = [:]
        func add(_ url: URL) {
            guard let entry = installed(at: url) else { return }
            entries[entry.id] = entry
        }
        for url in extras { add(url) }
        for directory in directories {
            guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            while let url = files.nextObject() as? URL {
                if Task.isCancelled { return [] }
                if files.level >= 2 || url.pathExtension.lowercased() == "app" { files.skipDescendants() }
                if url.pathExtension.lowercased() == "app" { add(url) }
            }
        }
        return entries.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}
