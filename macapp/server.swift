import Foundation
import Network
import CryptoKit

#if canImport(Darwin)
import Darwin
#endif

/// App 内嵌的极简 HTTP 服务。直接由 App 进程处理文件，
/// 因此只需要 App 本身拿到文件夹访问权限，不存在子进程继承问题。
final class SwiftServer {

    struct FolderInfo: Codable {
        let id: String
        let name: String
        let path: String
        let enabled: Bool?
    }

    /// 单例服务的引用，供窗口改状态时直接下发，无需重启监听。
    static weak var shared: SwiftServer?

    private var listener: NWListener?
    private var state: SyncState?
    private let queue = DispatchQueue(label: "netsync.server", qos: .userInitiated)
    /// 只在 `queue` 内访问的清单哈希缓存（见 hashcache.swift）
    private lazy var hashes = HashCache()
    /// PUT body 的增量 SHA-256 在独立串行队列推进，与收包/落盘重叠。
    /// 回 200 不等哈希收尾，只等 body 落盘；哈希在后台补齐后登记缓存。
    private let hashQueue = DispatchQueue(label: "netsync.hash", qos: .userInitiated)
    /// 同时在哈希队列里的块数上限，超限就暂停 receive，避免整文件堆在内存里。
    private static let maxPendingHashes = 4
    /// 每个目标路径最后一次成功 rename 的上传代际；后台哈希只认这个代际。
    /// 只在 `queue` 上访问。
    private var latestCommits: [String: UUID] = [:]

    /// 头部阶段缓冲上限；body 按 Content-Length 流式落盘，不再进内存。
    private static let maxHeaderBytes = 1 << 20
    /// 单请求 body 上限；仅测试用 NETSYNC_MAX_BODY_BYTES 覆盖，默认写死。
    private static let defaultMaxBodyBytes: Int64 = 8 << 30
    private var maxBodyBytes: Int64 {
        if let raw = ProcessInfo.processInfo.environment["NETSYNC_MAX_BODY_BYTES"],
           let n = Int64(raw), n >= 0 {
            return n
        }
        return Self.defaultMaxBodyBytes
    }

    func start(state: SyncState, port: UInt16) -> Bool {
        SwiftServer.shared = self
        self.state = state
        stop()
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            l.newConnectionHandler = { [weak self] conn in
                self?.handle(conn)
            }
            l.stateUpdateHandler = { st in
                if case .failed(let e) = st { NSLog("NetSync listener failed: %@", "\(e)") }
            }
            l.start(queue: queue)
            listener = l
            return true
        } catch {
            print("listen error: \(error)")
            return false
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    /// 配置变更（暂停设备等）无需重启监听，直接替换内存状态。
    func update(state newState: SyncState) {
        state = newState
    }

    // ---------------------------------------------------------------- 连接处理

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHead(conn, buffer: Data())
    }

    /// 第一阶段：只累积到 `\r\n\r\n`，上限 1MiB。
    /// 非 PUT 请求的 body 不参与路由（现有端点都不读 body）；
    /// PUT 把已收到的剩余字节交给流式 body 阶段。
    private func receiveHead(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isDone, error in
            guard let self else { return }
            if error != nil { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }

            if let headerEnd = buf.range(of: Data("\r\n\r\n".utf8)) {
                guard headerEnd.lowerBound <= Self.maxHeaderBytes else {
                    self.respond(conn, 400, json: ["error": "header too large"])
                    return
                }
                let head = String(decoding: buf[..<headerEnd.lowerBound], as: UTF8.self)
                let leftover = buf.subdata(in: headerEnd.upperBound..<buf.count)
                self.beginRequest(conn, head: head, leftover: leftover, isDone: isDone)
                return
            }
            if buf.count > Self.maxHeaderBytes {
                self.respond(conn, 400, json: ["error": "header too large"])
                return
            }
            if isDone { conn.cancel(); return }
            self.receiveHead(conn, buffer: buf)
        }
    }

    /// 解析请求行后分流：PUT /api/file 走流式上传，其余沿用一次性路由。
    private func beginRequest(_ conn: NWConnection, head: String, leftover: Data, isDone: Bool) {
        let firstLine = head.split(separator: "\r\n").first.map(String.init) ?? ""
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { self.respond(conn, 400, json: ["error": "bad request"]); return }
        let method = String(parts[0])
        let rawPath = String(parts[1])
        let comps = rawPath.split(separator: "?", maxSplits: 1)
        let path = String(comps[0])
        var query: [String: String] = [:]
        if comps.count > 1 {
            for pair in comps[1].split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    let k = String(kv[0]).removingPercentEncoding ?? String(kv[0])
                    let v = String(kv[1]).removingPercentEncoding ?? String(kv[1])
                    query[k] = v
                }
            }
        }

        if method == "PUT", path == "/api/file" {
            self.putRequest(conn, head: head, query: query, leftover: leftover, isDone: isDone)
            return
        }
        self.route(conn, head: head, method: method, path: path, query: query)
    }

    private func header(_ head: String, _ name: String) -> String? {
        for line in head.split(separator: "\r\n") {
            let parts = line.split(separator: ":", maxSplits: 1)
            if parts.count == 2, parts[0].lowercased() == name.lowercased() {
                return parts[1].trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    // ---------------------------------------------------------------- 路由

    private func route(_ conn: NWConnection, head: String, method: String, path: String,
                       query: [String: String]) {

        // 安装页 / 配对落地页 / APK 下载不需要令牌：手机还没装 App 时也能用
        if method == "GET", path == "/pair" {
            servePair(conn, state: state)
            return
        }
        // 扫码落地页的配对信息（无令牌，凭局域网直连获取）
        if method == "GET", path == "/api/pair" {
            guard let s = state else { respond(conn, 500, json: ["error": "not ready"]); return }
            respond(conn, 200, json: [
                "app": "NetSync", "v": 2,
                "name": Host.current().localizedName ?? "Mac",
                "host": lanIP(), "port": s.port, "token": s.token,
            ])
            return
        }
        if method == "GET", path == "/install" || path == "/netsync.apk" {
            serveInstall(conn, head: head, path: path)
            return
        }

        guard authorize(conn, head: head) else { return }

        switch (method, path) {
        case ("GET", "/api/ping"):
            respond(conn, 200, json: [
                "ok": true, "app": "NetSync", "version": "2.0",
                "name": Host.current().localizedName ?? "Mac",
                "folders": state?.folders.count ?? 0,
            ])

        case ("GET", "/api/folders"):
            let items = (state?.folders ?? []).filter { $0.enabled ?? true }.map { f -> [String: Any] in
                ["id": f.id, "name": f.name,
                 "exists": FileManager.default.fileExists(atPath: f.path),
                 "readable": FileManager.default.isReadableFile(atPath: f.path)]
            }
            respond(conn, 200, json: ["folders": items])

        case ("GET", "/api/diag"):
            let folder = folder(query["folder"])
            let start = Date()
            let files = folder == nil ? 0 : walkOnly(folder!)
            respond(conn, 200, json: [
                "count": files,
                "seconds": Date().timeIntervalSince(start),
                "error": lastError ?? "",
            ])

        case ("GET", "/api/manifest"):
            guard let folder = folder(query["folder"]) else { respond(conn, 404, json: ["error": "unknown folder"]); return }
            let files = manifest(folder)
            hashes.saveIfDirty()
            if let err = lastError {
                respond(conn, 500, json: ["error": err])
            } else {
                let device = header(head, "X-Device-Id") ?? "unknown"
            SwiftServer.noteSync(device: device, folder: folder.id, summary: "\(files.count) 个文件")
            respond(conn, 200, json: ["folder": folder.id, "files": files])
            }

        case ("GET", "/api/file"):
            // GET 不改变两端状态，忽略路径也允许读取（方案 A-4）
            guard let folder = folder(query["folder"]),
                  let rel = query["p"],
                  let url = safeURL(folder, rel) else {
                respond(conn, 404, json: ["error": "not found"]); return
            }
            sendFile(conn, url: url)

        case ("DELETE", "/api/file"):
            guard let folder = folder(query["folder"]),
                  let rel = query["p"],
                  let url = safeURL(folder, rel) else {
                respond(conn, 400, json: ["error": "bad path"]); return
            }
            if SyncPath.isIgnored(rel) {
                respond(conn, 403, json: ["error": "ignored path"]); return
            }
            try? FileManager.default.removeItem(at: url)
            latestCommits.removeValue(forKey: url.path)
            hashes.remove(folderId: folder.id, rel: SyncPath.key(rel))
            hashes.saveIfDirty()
            respond(conn, 200, json: ["ok": true])

        default:
            respond(conn, 404, json: ["error": "unknown endpoint"])
        }
    }

    private func folder(_ id: String?) -> Folder? {
        guard let id, let state else { return nil }
        return state.folders.first { $0.id == id && ($0.enabled ?? true) }
    }

    /// 鉴权 + 设备活跃 + 暂停。返回 false 表示已回包。
    private func authorize(_ conn: NWConnection, head: String) -> Bool {
        if header(head, "X-Sync-Token") != state?.token {
            respond(conn, 401, json: ["error": "bad token"])
            return false
        }
        touchDevice(head)

        // Mac 端可以对单台设备暂停同步
        if let device = header(head, "X-Device-Id"), state?.paused?[device] == true {
            respond(conn, 423, json: ["error": "paused", "message": "电脑端已暂停这台设备的同步"])
            return false
        }
        return true
    }

    // ---------------------------------------------------------------- 上传（流式）

    /// 一次 PUT 的 body 阶段状态。只活在 `queue` 上；收满 length 前不 rename。
    private final class UploadState {
        let conn: NWConnection
        let folderId: String
        let relKey: String
        let target: URL
        let tmp: URL
        let length: Int64
        let mtimeMs: Double?
        let device: String
        let handle: FileHandle
        let hashes: HashCache
        var hasher = SHA256()
        var received: Int64 = 0
        var finished = false
        /// 本次 PUT 的唯一代际，防止旧的同路径上传把哈希写进新内容。
        let generation = UUID()
        /// 已交给 hashQueue、尚未回传完成的块数；只在 `queue` 上读写。
        var pendingHashes = 0
        /// 因 pendingHashes 达到上限而暂停的 receive，等哈希追上来再续。
        var wantReceive = false
        /// 已 rename、已回 200；哈希可能还在后台补最后几块。
        var committed = false
        /// 提交时的 stat，后台哈希完成后按它登记缓存。
        var commitStat: HashCache.Stat?

        init(conn: NWConnection, folderId: String, relKey: String, target: URL, tmp: URL,
             length: Int64, mtimeMs: Double?, device: String, handle: FileHandle,
             hashes: HashCache) {
            self.conn = conn
            self.folderId = folderId
            self.relKey = relKey
            self.target = target
            self.tmp = tmp
            self.length = length
            self.mtimeMs = mtimeMs
            self.device = device
            self.handle = handle
            self.hashes = hashes
        }

        deinit {
            // 任何漏网的提前释放也不能留下半截文件或打开的描述符
            guard !finished else { return }
            try? handle.close()
            unlink(tmp.path)
        }
    }

    private func putRequest(_ conn: NWConnection, head: String, query: [String: String],
                            leftover: Data, isDone: Bool) {
        guard authorize(conn, head: head) else { return }
        guard let folder = folder(query["folder"]),
              let rel = query["p"],
              let url = safeURL(folder, rel) else {
            respond(conn, 400, json: ["error": "bad path"]); return
        }
        // 旧客户端仍可能上传忽略路径；在建目录/临时文件之前拒绝（T3 AC-2）
        if SyncPath.isIgnored(rel) {
            respond(conn, 403, json: ["error": "ignored path"]); return
        }
        // 先做路径/忽略策略判断，再要求长度：忽略路径永远回 403 而不是 411
        guard let rawLength = header(head, "Content-Length"),
              let length = Int64(rawLength), length >= 0 else {
            respond(conn, 411, json: ["error": "length required"]); return
        }
        guard length <= maxBodyBytes else {
            respond(conn, 413, json: ["error": "body too large"]); return
        }

        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        // 每次 PUT 唯一：同路径并发上传各自写自己的临时文件，互不截断/删除。
        // 仍以 .netsync-tmp 结尾，三端忽略规则不用改。
        let tmp = URL(fileURLWithPath: url.path + ".\(UUID().uuidString).netsync-tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else {
            respond(conn, 500, json: ["error": "write failed"]); return
        }
        let upload = UploadState(
            conn: conn,
            folderId: folder.id,
            relKey: SyncPath.key(rel),
            target: url,
            tmp: tmp,
            length: length,
            mtimeMs: header(head, "X-Mtime").flatMap { Double($0) },
            device: header(head, "X-Device-Id") ?? "unknown",
            handle: FileHandle(fileDescriptor: fd, closeOnDealloc: false),
            hashes: hashes)
        uploadConsume(upload, data: leftover, isDone: isDone)
    }

    private func uploadConsume(_ s: UploadState, data: Data, isDone: Bool) {
        guard !s.finished else { return }
        if !data.isEmpty {
            let remaining = s.length - s.received
            let take = Int(min(Int64(data.count), remaining))
            if take > 0 {
                // 直接写/哈希 slice，避免 `Data(...)` 把每个 1MiB 块再拷一遍
                let chunk = data.prefix(take)
                do {
                    try s.handle.write(contentsOf: chunk)
                } catch {
                    uploadFinish(s, status: 500, error: "write failed")
                    return
                }
                s.pendingHashes += 1
                hashQueue.async { [weak self] in
                    s.hasher.update(data: chunk)
                    guard let self else { return }
                    self.queue.async { self.hashDone(s) }
                }
                s.received += Int64(take)
            }
        }
        if s.received == s.length {
            // body 已收满：先落盘/回包，剩余哈希在后台收尾（有上限，不会堆积）
            uploadCommit(s)
        } else if isDone {
            uploadFinish(s, status: 400, error: "incomplete body")
        } else if s.pendingHashes < Self.maxPendingHashes {
            uploadReceiveMore(s)
        } else {
            s.wantReceive = true
        }
    }

    private func uploadReceiveMore(_ s: UploadState) {
        guard !s.finished else { return }
        let remaining = s.length - s.received
        guard remaining > 0 else { uploadCommit(s); return }
        let want = Int(min(Int64(1 << 20), remaining))
        s.conn.receive(minimumIncompleteLength: 1, maximumLength: want) { [weak self] data, _, isDone, error in
            guard let self else { return }
            if error != nil {
                self.uploadFinish(s, status: 400, error: "connection lost")
                return
            }
            self.uploadConsume(s, data: data ?? Data(), isDone: isDone)
        }
    }

    /// 一个块的哈希完成；回到 `queue` 后续收包或提交。
    private func hashDone(_ s: UploadState) {
        s.pendingHashes -= 1
        if s.committed {
            if s.pendingHashes == 0 { finalizeHashes(s) }
        } else if !s.finished && s.wantReceive && s.pendingHashes < Self.maxPendingHashes {
            s.wantReceive = false
            uploadReceiveMore(s)
        }
    }

    /// 在 hashQueue 上收尾（只让该队列碰 hasher），再回 `queue` 登记缓存。
    /// 哈希是后台补的，不能拖慢 PUT 的 200；登记用提交时的 stat，
    /// 期间文件被再次 PUT 替换也不会把旧哈希记到新内容上。
    private func finalizeHashes(_ s: UploadState) {
        hashQueue.async { [weak self] in
            let sha = s.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard let self else { return }
            self.queue.async {
                // 后台哈希期间文件可能被再次 PUT/DELETE；代际或 stat 变了就不登记旧内容
                guard self.latestCommits[s.target.path] == s.generation,
                      let st = s.commitStat, let now = HashCache.stat(s.target),
                      now.size == st.size, now.mtimeMs == st.mtimeMs,
                      now.ctimeMs == st.ctimeMs else { return }
                s.hashes.record(folderId: s.folderId, rel: s.relKey, sha: sha, stat: st)
                s.hashes.saveIfDirty()
                self.latestCommits.removeValue(forKey: s.target.path)
            }
        }
    }

    /// 收满 Content-Length 才走到这里；rename 在同卷上是原子的。
    private func uploadCommit(_ s: UploadState) {
        guard !s.finished else { return }
        s.finished = true
        try? s.handle.close()
        if let ms = s.mtimeMs {
            try? FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: ms / 1000)],
                ofItemAtPath: s.tmp.path)
        }
        guard rename(s.tmp.path, s.target.path) == 0 else {
            unlink(s.tmp.path)
            respond(s.conn, 500, json: ["error": "write failed"])
            return
        }
        s.committed = true
        s.commitStat = HashCache.stat(s.target)
        latestCommits[s.target.path] = s.generation
        SwiftServer.noteSync(device: s.device, folder: s.folderId, summary: "手机 → 电脑")
        respond(s.conn, 200, json: ["ok": true])
        // 只差最后几块的哈希：后台算完再登记，不占 PUT 的墙钟时间
        if s.pendingHashes == 0 { finalizeHashes(s) }
    }

    /// 失败/中断：关描述符、删临时文件，目标文件绝不碰。
    private func uploadFinish(_ s: UploadState, status: Int, error: String) {
        guard !s.finished else { return }
        s.finished = true
        try? s.handle.close()
        unlink(s.tmp.path)
        respond(s.conn, status, json: ["error": error])
    }

    // ---------------------------------------------------------------- 下载（流式）

    /// GET：header 只发一次，body 按 1MiB 循环读文件；Content-Length 取实际文件大小。
    private func sendFile(_ conn: NWConnection, url: URL) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attrs[.type] as? FileAttributeType) == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let handle = try? FileHandle(forReadingFrom: url) else {
            respond(conn, 404, json: ["error": "not found"])
            return
        }
        let head = "HTTP/1.1 200 OK\r\n"
            + "Content-Type: application/octet-stream\r\n"
            + "Content-Length: \(size)\r\n"
            + "Connection: close\r\n\r\n"
        if size == 0 {
            try? handle.close()
            conn.send(content: Data(head.utf8), contentContext: .defaultMessage, isComplete: true,
                      completion: .contentProcessed { _ in conn.cancel() })
            return
        }
        conn.send(content: Data(head.utf8), contentContext: .defaultMessage, isComplete: false,
                  completion: .contentProcessed { _ in })
        streamFile(conn, handle: handle, remaining: size)
    }

    private func streamFile(_ conn: NWConnection, handle: FileHandle, remaining: Int64) {
        guard remaining > 0 else {
            try? handle.close()
            conn.cancel()
            return
        }
        let want = Int(min(Int64(1 << 20), remaining))
        guard let chunk = try? handle.read(upToCount: want), !chunk.isEmpty else {
            // 文件被截断/读失败：声明长度已无法补足，断开让客户端判错
            try? handle.close()
            conn.cancel()
            return
        }
        let isLast = Int64(chunk.count) >= remaining
        conn.send(content: chunk, contentContext: .defaultMessage, isComplete: isLast,
                  completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? handle.close()
                conn.cancel()
                return
            }
            if isLast {
                try? handle.close()
                conn.cancel()
            } else {
                self?.streamFile(conn, handle: handle, remaining: remaining - Int64(chunk.count))
            }
        })
    }

    /// 手机没装 App 时，用浏览器打开 http://<mac-ip>:8765/install 就能下载并配对。
    private func serveInstall(_ conn: NWConnection, head: String, path: String) {
        if path == "/netsync.apk" {
            // 优先用 App 内自带的包，仓库里的开发目录仅作回退
            let bundled = bundleDir().appendingPathComponent("Resources/out/netsync.apk")
            let apk = FileManager.default.fileExists(atPath: bundled.path)
                ? bundled
                : baseDir().appendingPathComponent("out/netsync.apk")
            guard let data = FileManager.default.contents(atPath: apk.path) else {
                respond(conn, 404, json: ["error": "apk not found"])
                return
            }
            sendRaw(conn, status: 200, headers: [
                "Content-Type": "application/vnd.android.package-archive",
                "Content-Disposition": "attachment; filename=netsync.apk",
                "Content-Length": "\(data.count)",
            ], body: data)
            return
        }

        guard let s = state else {
            respond(conn, 500, json: ["error": "not ready"])
            return
        }
        let payload = "{\"v\":2,\"app\":\"NetSync\",\"host\":\"\(lanIP())\",\"port\":\(s.port),\"token\":\"\(s.token)\"}"
        let pairURL = "netsync://pair?data=" + (payload.addingPercentEncoding(
            withAllowedCharacters: .alphanumerics) ?? "")
        let esc = { (t: String) in
            t.replacingOccurrences(of: "&", with: "&amp;")
             .replacingOccurrences(of: "<", with: "&lt;")
             .replacingOccurrences(of: ">", with: "&gt;")
        }
        let html = """
        <!doctype html><html lang="zh-CN"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>安装内网同步</title>
        <style>
        body{font-family:-apple-system,"PingFang SC",sans-serif;margin:0;padding:28px 20px;
             background:#f7f7f8;color:#1d1d1f}
        h1{font-size:22px;margin:0 0 6px}
        p{color:#6e6e73;font-size:14px;line-height:1.6}
        a.btn{display:block;text-align:center;background:#0a84ff;color:#fff;text-decoration:none;
              padding:15px;border-radius:12px;font-size:17px;font-weight:600;margin:22px 0}
        code{background:#e9e9ec;padding:3px 6px;border-radius:5px;font-size:13px}
        .card{background:#fff;border-radius:12px;padding:16px;margin-top:16px}
        </style>
        <h1>安装「内网同步」</h1>
        <p>手机和这台 Mac 连同一个 Wi-Fi，然后点下面的按钮。</p>
        <a class="btn" href="/netsync.apk">下载并安装 App</a>
        <div class="card">
          <p style="margin:0 0 8px"><b>装好之后：</b></p>
          <p style="margin:0">1. 打开 App，允许「所有文件访问」<br>
             2. 回到本页再扫一次 Mac 上的二维码<br>
             3. 之后自动同步，不用再操作</p>
        </div>
        <div class="card">
          <p style="margin:0 0 6px"><b>也可以手动配对</b></p>
          <p style="margin:0">地址 <code>\(esc(lanIP())):\(s.port)</code><br>
             令牌 <code style="word-break:break-all">\(esc(s.token))</code></p>
          <p style="margin:8px 0 0;font-size:12px;color:#8e8e93">\(esc(String(pairURL.prefix(60))))…</p>
        </div>
        </html>
        """
        sendRaw(conn, status: 200, headers: [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Length": "\(html.utf8.count)",
        ], body: Data(html.utf8))
    }

    /// 扫码后的统一落地页：已装 App 可直接打开并配对，没装则先下载。
    private func servePair(_ conn: NWConnection, state s: SyncState?) {
        guard let s else { respond(conn, 500, json: ["error": "not ready"]); return }
        let host = lanIP()
        let payload = "{\"v\":2,\"app\":\"NetSync\",\"host\":\"\(host)\",\"port\":\(s.port),\"token\":\"\(s.token)\"}"
        let escaped = payload.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        let pairURL = "netsync://pair?data=\(escaped)"

        func esc(_ t: String) -> String {
            t.replacingOccurrences(of: "&", with: "&amp;")
             .replacingOccurrences(of: "<", with: "&lt;")
             .replacingOccurrences(of: ">", with: "&gt;")
        }

        let html = """
        <!doctype html><html lang="zh-CN"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>内网同步 · 配对</title>
        <style>
        :root{color-scheme:light}
        *{box-sizing:border-box}
        body{font-family:-apple-system,"PingFang SC",sans-serif;margin:0;padding:44px 22px;
             background:#F5F5F7;color:#1D1D1F;-webkit-font-smoothing:antialiased}
        .wrap{max-width:420px;margin:0 auto}
        .eyebrow{font-size:11px;letter-spacing:.14em;color:#86868B;text-transform:uppercase}
        h1{font-size:27px;letter-spacing:-.02em;margin:10px 0 6px}
        p.lead{color:#6E6E73;font-size:14px;line-height:1.6;margin:0}
        .card{background:#fff;border:1px solid #E5E5EA;border-radius:18px;padding:18px;margin-top:22px}
        .card h2{font-size:13px;margin:0 0 4px}
        .card p{margin:0;color:#6E6E73;font-size:12px;line-height:1.6}
        a.btn{display:block;text-align:center;text-decoration:none;border-radius:14px;
              padding:15px;font-size:15px;font-weight:600;margin-top:14px}
        .primary{background:#1D1D1F;color:#fff}
        .ghost{background:#fff;border:1px solid #E5E5EA;color:#1D1D1F}
        .row{display:flex;align-items:center;gap:10px;margin-top:14px}
        .dot{width:8px;height:8px;border-radius:50%;background:#34C759;flex:none}
        .muted{font-size:11px;color:#86868B}
        code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12px;
             background:#F4F4F6;padding:3px 7px;border-radius:6px;word-break:break-all}
        .step{display:flex;gap:10px;margin-top:12px;font-size:13px;color:#424245}
        .idx{width:18px;height:18px;border-radius:50%;background:#F2F2F4;color:#6E6E73;
             font-size:10px;display:flex;align-items:center;justify-content:center;flex:none}
        </style>
        <div class="wrap">
          <div class="eyebrow">NetSync · 局域网直传</div>
          <h1>连接这台 Mac</h1>
          <p class="lead">文件只在这台 Mac 和你的手机之间传输，不经过任何云端。</p>

          <a class="btn primary" href="\(pairURL)">打开「内网同步」并配对</a>
          <a class="btn ghost" href="/netsync.apk">先下载 Android 安装包</a>

          <div class="card">
            <h2>还没有安装 App？</h2>
            <p>先点上面的「下载」，装好后回到这里再点「打开并配对」。</p>
            <div class="step"><span class="idx">1</span><span>下载并安装内网同步</span></div>
            <div class="step"><span class="idx">2</span><span>回到本页，点「打开并配对」</span></div>
            <div class="step"><span class="idx">3</span><span>允许文件访问，之后自动同步</span></div>
          </div>

          <div class="card">
            <div class="row"><span class="dot"></span><b style="font-size:13px">\(esc(Host.current().localizedName ?? "Mac"))</b></div>
            <p style="margin-top:8px">地址 <code>\(esc(host)):\(s.port)</code></p>
            <p class="muted" style="margin-top:8px">两边需要连在同一个 Wi-Fi。</p>
          </div>
        </div>
        </html>
        """
        sendRaw(conn, status: 200, headers: [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Length": "\(html.utf8.count)",
        ], body: Data(html.utf8))
    }

    private func safeURL(_ folder: Folder, _ rel: String) -> URL? {
        guard !rel.isEmpty, !rel.hasPrefix("/") else { return nil }
        let base = URL(fileURLWithPath: folder.path).standardizedFileURL
        let target = URL(fileURLWithPath: rel, relativeTo: base).standardizedFileURL
        // 必须严格位于文件夹内：/a/b 不能放行 /a/bc；空路径/`.` 解析成根目录本身也拒绝
        let basePath = base.path
        let prefix = basePath.hasSuffix("/") ? basePath : basePath + "/"
        guard target.path != basePath, target.path.hasPrefix(prefix) else { return nil }
        return target
    }

    // ---------------------------------------------------------------- 清单

    private var lastError: String?

    /// 设备 -> 文件夹 -> 同步摘要，供界面展示
    static var syncState: [String: [String: String]] = [:]

    static func noteSync(device: String, folder: String, summary: String) {
        syncState[device, default: [:]][folder] = summary
    }

    private func walkOnly(_ folder: Folder) -> Int {
        lastError = nil
        var n = 0
        var stack: [(URL, String)] = [(URL(fileURLWithPath: folder.path), "")]
        while let (dir, prefix) = stack.popLast() {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey],
                options: []) else {
                lastError = "无法读取 \(dir.path)"
                return n
            }
            for url in entries {
                let name = url.lastPathComponent
                let rel = prefix.isEmpty ? name : prefix + "/" + name
                if SyncPath.isIgnored(rel) { continue }
                let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                if isDir { stack.append((url, rel)) } else { n += 1 }
            }
        }
        return n
    }

    private func manifest(_ folder: Folder) -> [[String: Any]] {
        lastError = nil
        let base = URL(fileURLWithPath: folder.path)
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        var out: [[String: Any]] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        var stack: [(URL, String)] = [(base, "")]
        while let (dir, prefix) = stack.popLast() {
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: keys,
                options: []) else {
                lastError = "无法读取 \(dir.path)，请在 Mac 上允许 NetSync 访问该文件夹"
                return []
            }
            for url in entries {
                let name = url.lastPathComponent
                let rel = prefix.isEmpty ? name : prefix + "/" + name
                if SyncPath.isIgnored(rel) { continue }
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    stack.append((url, rel))
                    continue
                }
                // 普通文件走缓存：size + mtime + ctime 全等才算命中；
                // lstat 失败（含符号链接）不缓存，保持旧行为现算。
                if let st = HashCache.stat(url) {
                    let h = hashes.hash(folderId: folder.id, rel: SyncPath.key(rel),
                                        url: url, stat: st) ?? ""
                    out.append([
                        "p": rel,
                        "s": Int(st.size),
                        "m": Int(st.mtimeMs),
                        "h": h,
                    ])
                } else {
                    let size = values?.fileSize ?? 0
                    let mtime = values?.contentModificationDate ?? Date(timeIntervalSince1970: 0)
                    out.append([
                        "p": rel,
                        "s": size,
                        "m": Int(mtime.timeIntervalSince1970 * 1000),
                        "h": HashCache.sha256(url) ?? "",
                    ])
                }
            }
        }
        return out
    }

    // ---------------------------------------------------------------- 响应

    private func respond(_ conn: NWConnection, _ code: Int, json: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        sendRaw(conn, status: code, headers: [
            "Content-Type": "application/json; charset=utf-8",
            "Content-Length": "\(data.count)",
        ], body: data)
    }

    private func sendRaw(_ conn: NWConnection, status: Int, headers: [String: String], body: Data) {
        var head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "ERR")\r\n"
        for (k, v) in headers { head += "\(k): \(v)\r\n" }
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func touchDevice(_ head: String) {
        guard let id = header(head, "X-Device-Id"), !id.isEmpty else { return }
        let name = header(head, "X-Device-Name") ?? "Android"
        // 以磁盘上的最新配置为准再合并 peers，避免把外部改动（新增/移除目录）覆盖掉
        guard var s = loadState() ?? state else { return }
        let now = Date()
        let formatter = ISO8601DateFormatter()
        let removed = PeerPresence.prune(&s, now: now)
            + PeerPresence.pruneDuplicates(of: id, name: name, in: &s, now: now)
        for old in removed { SwiftServer.syncState.removeValue(forKey: old) }
        s.peers[id] = Peer(name: name, lastSeen: formatter.string(from: now))
        state = s
        saveState(s)
    }
}
