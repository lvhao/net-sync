import Foundation
import CryptoKit

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// 清单哈希缓存（v2）。
///
/// 服务本身是串行队列，本类只在队列内访问，因此不加锁。
/// 缓存文件与 Python 服务共用：顶层只允许 `v` / `entries` 两个字段，
/// 加载时只认 `"v":2`，其余（旧格式/损坏）一律丢弃重算，不报错。
final class HashCache {

    /// 一个文件的哈希与内容代际。JSON 里按定长数组编码：
    /// `[size, mtimeMs, ctimeMs, sha256]`。
    struct Entry: Codable {
        let size: Int64
        let mtimeMs: Int64
        let ctimeMs: Int64
        let sha: String

        init(size: Int64, mtimeMs: Int64, ctimeMs: Int64, sha: String) {
            self.size = size
            self.mtimeMs = mtimeMs
            self.ctimeMs = ctimeMs
            self.sha = sha
        }

        init(from decoder: Decoder) throws {
            var box = try decoder.unkeyedContainer()
            size = try box.decode(Int64.self)
            mtimeMs = try box.decode(Int64.self)
            ctimeMs = try box.decode(Int64.self)
            sha = try box.decode(String.self)
        }

        func encode(to encoder: Encoder) throws {
            var box = encoder.unkeyedContainer()
            try box.encode(size)
            try box.encode(mtimeMs)
            try box.encode(ctimeMs)
            try box.encode(sha)
        }
    }

    private struct FileFormat: Codable {
        let v: Int
        let entries: [String: Entry]
    }

    /// `lstat` 的结果。ctime 只能从这一层拿到（URLResourceValues 不暴露），
    /// 它是“内容代际”信号：write/utime/rename 都会更新。
    struct Stat {
        let size: Int64
        let mtimeMs: Int64
        let ctimeMs: Int64
    }

    static let version = 2
    static let saveInterval: TimeInterval = 1

    private let fileURL: URL
    private var entries: [String: Entry]
    private var dirty = false
    private var lastSave = Date.distantPast

    init(fileURL: URL = stateDir.appendingPathComponent("hashes.json")) {
        self.fileURL = fileURL
        self.entries = [:]
        load()
    }

    /// 解析失败、写坏、旧格式（无 `"v":2`）都当成空缓存，交给清单重算。
    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let parsed = try? JSONDecoder().decode(FileFormat.self, from: data),
              parsed.v == Self.version else {
            entries = [:]
            return
        }
        entries = parsed.entries
    }

    /// 只缓存普通文件。符号链接等其它类型返回 nil，由调用方每次现算。
    static func stat(_ url: URL) -> Stat? {
        #if canImport(Darwin)
        var info = Darwin.stat()
        #else
        var info = stat_t()
        #endif
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return nil }
        #if canImport(Darwin)
        let mtime = info.st_mtimespec
        let ctime = info.st_ctimespec
        #else
        let mtime = info.st_mtim
        let ctime = info.st_ctim
        #endif
        return Stat(
            size: Int64(info.st_size),
            mtimeMs: Int64(mtime.tv_sec) * 1000 + Int64(mtime.tv_nsec) / 1_000_000,
            ctimeMs: Int64(ctime.tv_sec) * 1000 + Int64(ctime.tv_nsec) / 1_000_000)
    }

    /// 命中返回旧哈希；未命中则整文件计算并写入内存缓存。
    /// 读文件失败返回 nil（调用方保持 `h` 为空），不写入缓存。
    func hash(folderId: String, rel: String, url: URL, stat: Stat) -> String? {
        let key = folderId + ":" + rel
        if let cached = entries[key],
           cached.size == stat.size,
           cached.mtimeMs == stat.mtimeMs,
           cached.ctimeMs == stat.ctimeMs {
            return cached.sha
        }
        guard let sha = Self.sha256(url) else { return nil }
        entries[key] = Entry(size: stat.size, mtimeMs: stat.mtimeMs,
                             ctimeMs: stat.ctimeMs, sha: sha)
        dirty = true
        return sha
    }

    /// PUT 成功后登记本次写入字节的 SHA-256 与新 stat。
    func record(folderId: String, rel: String, sha: String, stat: Stat) {
        entries[folderId + ":" + rel] = Entry(size: stat.size, mtimeMs: stat.mtimeMs,
                                              ctimeMs: stat.ctimeMs, sha: sha)
        dirty = true
    }

    /// DELETE 成功后删除键；下次同名文件重建时必然重算。
    func remove(folderId: String, rel: String) {
        entries.removeValue(forKey: folderId + ":" + rel)
        dirty = true
    }

    /// 距上次落盘 ≥1s 才写，把批量上传合并成一次全量 JSON 写。
    /// 进程被杀最多丢 1s 的更新；ctime 保证重启后不会误命中。
    func saveIfDirty(now: Date = Date()) {
        guard dirty, now.timeIntervalSince(lastSave) >= Self.saveInterval else { return }
        // 写失败也等满一个间隔再重试，避免磁盘只读时每个请求都写一遍
        lastSave = now
        guard let data = try? JSONEncoder().encode(FileFormat(v: Self.version, entries: entries)) else {
            return
        }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard (try? data.write(to: fileURL, options: .atomic)) != nil else { return }
        dirty = false
    }

    static func sha256(_ url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try? handle.read(upToCount: 1 << 20) ?? Data()
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
