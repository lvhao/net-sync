import CryptoKit
import Foundation

struct SyncStats: Sendable {
    var uploaded = 0
    var downloaded = 0
    var deleted = 0
    var conflicts = 0
    var unchanged = 0
    var failed = 0
    var aborted = false

    var summary: String {
        if aborted { return "已中断" }
        if uploaded + downloaded + deleted + conflicts + failed == 0 { return "已是最新" }
        var parts: [String] = []
        if downloaded > 0 { parts.append("下载 \(downloaded)") }
        if uploaded > 0 { parts.append("上传 \(uploaded)") }
        if deleted > 0 { parts.append("删除 \(deleted)") }
        if conflicts > 0 { parts.append("冲突 \(conflicts)") }
        if failed > 0 { parts.append("失败 \(failed)") }
        return parts.joined(separator: "  ")
    }
}

typealias SyncProgress = @Sendable (_ message: String, _ done: Int, _ total: Int) async -> Void

/// 单个文件夹的双向同步：基线 + 三方比对。
struct SyncEngine: Sendable {
    let api: ApiClient
    let folder: RemoteFolder
    let local: ResolvedFolder
    let progress: SyncProgress

    /// 与 Mac 端 server.swift 的忽略规则保持一致，避免把 .DS_Store、
    /// 数据库临时文件等反复当成“新文件”上传。
    private static let skipDirs: Set<String> = [
        ".git", ".obsidian", ".smart-env", ".netsync", ".cursor", ".claude",
        ".agents", ".copilot", "copilot", "node_modules", "__pycache__", ".venv",
        "videos",
    ]
    private static let ignoreSuffixes = [
        ".part", ".netsync-tmp", ".conflict-", ".sync-conflict-",
    ]
    private static let ignoreNames: Set<String> = [
        ".DS_Store", ".AppleDouble", ".LSOverride", ".netsync-state", ".netsync-sent",
    ]
    private static let ignoreExtensions: Set<String> = [
        "db", "db-wal", "db-shm", "sqlite", "sqlite-wal", "sqlite-shm",
    ]

    private struct LocalFile {
        let url: URL
        let size: Int64
        let mtime: Int64
    }

    func run() async throws -> SyncStats {
        try await local.withAccess {
            try await runInner()
        }
    }

    private func runInner() async throws -> SyncStats {
        var stats = SyncStats()
        let root = local.url
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        await progress("读取电脑端文件列表…", 0, 1)
        let remoteList = try await api.manifest(folderId: folder.id)
        var remote: [String: RemoteFile] = [:]
        for file in remoteList { remote[file.path] = file }

        let localFiles = scanLocal(root: root)
        let baseline = SyncBaseline.load(root: root)
        var after: [String: BaselineEntry] = [:]

        let all = Set(remote.keys).union(localFiles.keys)
        let total = all.count
        var done = 0

        for rel in all {
            if Task.isCancelled {
                stats.aborted = true
                break
            }
            let r = remote[rel]
            let l = localFiles[rel]
            let b = baseline.entries[rel]
            done += 1

            do {
                if let r, let l {
                    let localMtime = l.mtime
                    let sameAsBase = b != nil
                        && b!.size == l.size
                        && abs(b!.mtime - localMtime) <= 2000
                    if sameAsBase
                        && r.size == l.size
                        && abs(r.mtime - localMtime) <= 2000
                        && r.hash == b!.hash {
                        stats.unchanged += 1
                        after[rel] = b
                        continue
                    }

                    let localHash = try sha256(l.url)
                    if localHash == r.hash {
                        stats.unchanged += 1
                        after[rel] = BaselineEntry(size: l.size, mtime: localMtime, hash: localHash)
                        continue
                    }

                    let localChanged = b == nil || localHash != b!.hash
                    let remoteChanged = b == nil || r.hash != b!.hash

                    if localChanged && !remoteChanged {
                        try await api.upload(folderId: folder.id, path: rel,
                                             from: l.url, mtime: localMtime)
                        stats.uploaded += 1
                        after[rel] = BaselineEntry(size: l.size, mtime: localMtime, hash: localHash)
                    } else if !localChanged && remoteChanged {
                        try await download(r, rel: rel, root: root)
                        stats.downloaded += 1
                        after[rel] = BaselineEntry(size: r.size, mtime: r.mtime, hash: r.hash)
                    } else if !localChanged {
                        // 基线缺失或陈旧，但两边内容不同：按较新一侧处理
                        if localMtime >= r.mtime {
                            try await api.upload(folderId: folder.id, path: rel,
                                                 from: l.url, mtime: localMtime)
                            stats.uploaded += 1
                            after[rel] = BaselineEntry(size: l.size, mtime: localMtime,
                                                       hash: localHash)
                        } else {
                            try await download(r, rel: rel, root: root)
                            stats.downloaded += 1
                            after[rel] = BaselineEntry(size: r.size, mtime: r.mtime, hash: r.hash)
                        }
                    } else {
                        // 两边都改过：保留较新，另一份存成副本
                        let conflict = try safeURL(root: root,
                                                   rel: "\(rel).conflict-\(localMtime)")
                        try copy(l.url, to: conflict)
                        if localMtime >= r.mtime {
                            try await api.upload(folderId: folder.id, path: rel,
                                                 from: l.url, mtime: localMtime)
                            stats.uploaded += 1
                            after[rel] = BaselineEntry(size: l.size, mtime: localMtime,
                                                       hash: localHash)
                        } else {
                            try await download(r, rel: rel, root: root)
                            stats.downloaded += 1
                            after[rel] = BaselineEntry(size: r.size, mtime: r.mtime, hash: r.hash)
                        }
                        stats.conflicts += 1
                    }
                } else if let r {
                    if b != nil {
                        // 上次同步时还在、现在本地没有 → 用户在手机上删除
                        try await api.delete(folderId: folder.id, path: rel)
                        stats.deleted += 1
                    } else {
                        try await download(r, rel: rel, root: root)
                        stats.downloaded += 1
                        after[rel] = BaselineEntry(size: r.size, mtime: r.mtime, hash: r.hash)
                    }
                } else if let l {
                    if b != nil {
                        // 上次同步时还在、现在电脑上没有 → 在电脑上删除
                        try FileManager.default.removeItem(at: l.url)
                        stats.deleted += 1
                    } else {
                        let hash = try sha256(l.url)
                        try await api.upload(folderId: folder.id, path: rel,
                                             from: l.url, mtime: l.mtime)
                        stats.uploaded += 1
                        after[rel] = BaselineEntry(size: l.size, mtime: l.mtime, hash: hash)
                    }
                }
            } catch {
                stats.failed += 1
                await progress("失败：\(rel) — \(error.localizedDescription)", done, total)
                if let b { after[rel] = b }
            }

            if done % 5 == 0 || done == total {
                await progress("同步中 \(done)/\(total)", done, total)
            }
        }

        if !stats.aborted {
            SyncBaseline(entries: after).save(root: root)
        }
        await progress(stats.summary, total, total)
        return stats
    }

    private func download(_ remote: RemoteFile, rel: String, root: URL) async throws {
        let target = try safeURL(root: root, rel: rel)
        try await api.download(folderId: folder.id, path: rel, to: target)
        let date = Date(timeIntervalSince1970: Double(remote.mtime) / 1000)
        try? FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: target.path)
    }

    private func safeURL(root: URL, rel: String) throws -> URL {
        let parts = rel.split(separator: "/", omittingEmptySubsequences: false)
        guard !rel.isEmpty, !rel.hasPrefix("/"), !parts.contains("..") else {
            throw NetSyncError.file("文件路径无效")
        }
        return root.appendingPathComponent(rel, isDirectory: false)
    }

    private func scanLocal(root: URL) -> [String: LocalFile] {
        var out: [String: LocalFile] = [:]
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants], errorHandler: nil) else {
            return out
        }
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            let full = url.standardizedFileURL.path
            guard full.hasPrefix(rootPath + "/") else { continue }
            let rel = String(full.dropFirst(rootPath.count + 1))
            let values = try? url.resourceValues(forKeys: Set(keys))

            if values?.isDirectory == true {
                if Self.shouldSkip(name: name, rel: rel) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if Self.shouldSkip(name: name, rel: rel) { continue }
            guard let size = values?.fileSize,
                  let mtime = values?.contentModificationDate else { continue }
            out[rel] = LocalFile(url: url,
                                 size: Int64(size),
                                 mtime: Int64(mtime.timeIntervalSince1970 * 1000))
        }
        return out
    }

    private static func shouldSkip(name: String, rel: String) -> Bool {
        if ignoreNames.contains(name) || ignoreNames.contains(rel) { return true }
        if ignoreSuffixes.contains(where: { name.contains($0) }) { return true }
        if ignoreExtensions.contains((name as NSString).pathExtension.lowercased()) {
            return true
        }
        if skipDirs.contains(name) || skipDirs.contains(rel) { return true }
        return false
    }

    private func sha256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func copy(_ source: URL, to destination: URL) throws {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.copyItem(at: source, to: destination)
    }
}
