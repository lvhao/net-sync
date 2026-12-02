import Foundation

/// 同步目标目录。用户通过文件选择器选中的目录需要 security scope。
struct ResolvedFolder: Sendable {
    let url: URL
    let securityScoped: Bool

    func withAccess<T>(_ body: () async throws -> T) async rethrows -> T {
        let started = securityScoped ? url.startAccessingSecurityScopedResource() : false
        defer {
            if started { url.stopAccessingSecurityScopedResource() }
        }
        return try await body()
    }
}

enum LocalFolder {
    /// 没有手动选择时，默认放在 App 的 Documents/<文件夹名>，在“文件”App 里可以看到。
    static func defaultURL(name: String) throws -> URL {
        let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = root.appendingPathComponent(safeName(name), isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func makeBookmark(for url: URL) throws -> Data {
        try url.bookmarkData(options: .minimalBookmark,
                             includingResourceValuesForKeys: nil,
                             relativeTo: nil)
    }

    static func resolve(_ pair: FolderPair) throws -> ResolvedFolder {
        if let bookmark = pair.bookmark {
            var stale = false
            let url = try URL(resolvingBookmarkData: bookmark,
                              options: [.withoutUI],
                              relativeTo: nil,
                              bookmarkDataIsStale: &stale)
            return ResolvedFolder(url: url, securityScoped: true)
        }
        let url = URL(fileURLWithPath: pair.localPath, isDirectory: true)
        let scoped = !url.path.hasPrefix(FileManager.default.urls(for: .documentDirectory,
                                                                  in: .userDomainMask)[0].path)
        return ResolvedFolder(url: url, securityScoped: scoped)
    }

    static func safeName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/:\\")
        let cleaned = name.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "NetSync" : cleaned
    }
}
