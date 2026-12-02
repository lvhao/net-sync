import Foundation

struct BaselineEntry: Equatable, Sendable {
    var size: Int64
    var mtime: Int64
    var hash: String
}

/// 与 Android 端相同的 v3 行格式，便于两边共用同一套基线思路。
struct SyncBaseline {
    private static let filename = ".netsync-state"
    private static let version = "v3"

    var entries: [String: BaselineEntry] = [:]

    static func load(root: URL) -> SyncBaseline {
        let url = root.appendingPathComponent(filename)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return SyncBaseline()
        }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.trimmingCharacters(in: .whitespaces) == version else {
            return SyncBaseline()
        }
        lines.removeFirst()
        var result = SyncBaseline()
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count == 4,
                  let size = Int64(parts[1]),
                  let mtime = Int64(parts[2]) else { continue }
            result.entries[String(parts[0])] = BaselineEntry(
                size: size, mtime: mtime, hash: String(parts[3]))
        }
        return result
    }

    func save(root: URL) {
        var text = Self.version + "\n"
        for (path, entry) in entries {
            text += "\(path)\t\(entry.size)\t\(entry.mtime)\t\(entry.hash)\n"
        }
        let url = root.appendingPathComponent(Self.filename)
        try? Data(text.utf8).write(to: url, options: .atomic)
    }
}
