import Foundation

/// 三端共用的忽略规则（唯一权威表见 docs/netsync-perf-plan.md §2.1）。
/// `rel` 以 "/" 分隔、无前导 "/"；目录名匹配任意一层 component，
/// 其余规则只匹配 basename。大小写敏感。
enum SyncPath {

    static let dirNames: Set<String> = [
        ".git", ".obsidian", ".smart-env", ".netsync", ".cursor", ".claude",
        ".agents", ".copilot", "copilot", "node_modules", "__pycache__", ".venv",
        "videos",
    ]

    static let exactNames: Set<String> = [
        ".DS_Store", ".AppleDouble", ".LSOverride", ".netsync-state", ".netsync-sent",
    ]

    static let prefixes = ["._"]

    static let suffixes = [".part", ".netsync-tmp", ".swp", ".swo", "~"]

    static let infixes = [".conflict-", ".sync-conflict-"]

    /// 数据库文件默认不同步：运行中的 SQLite/WAL 无法安全传输
    static let extensions: Set<String> = [
        "db", "db-wal", "db-shm", "sqlite", "sqlite-wal", "sqlite-shm",
    ]

    /// T1 会把它实现成 NFC；T3 先保留原值，避免改变现有键。
    static func key(_ rel: String) -> String {
        return rel
    }

    static func isIgnored(_ rel: String) -> Bool {
        let components = rel.split(separator: "/", omittingEmptySubsequences: true)
        guard let last = components.last else { return false }

        for component in components where dirNames.contains(String(component)) {
            return true
        }

        let name = String(last)
        if exactNames.contains(name) { return true }
        if prefixes.contains(where: { name.hasPrefix($0) }) { return true }
        if suffixes.contains(where: { name.hasSuffix($0) }) { return true }
        if infixes.contains(where: { name.contains($0) }) { return true }
        if extensions.contains((name as NSString).pathExtension) { return true }
        return false
    }
}
