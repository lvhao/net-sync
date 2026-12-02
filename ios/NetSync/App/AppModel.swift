import Combine
import Foundation

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var pairing: Pairing?
    @Published private(set) var folders: [RemoteFolder] = []
    @Published private(set) var connected = false
    @Published private(set) var remoteActive = false
    @Published private(set) var syncing = false
    @Published private(set) var progressDone = 0
    @Published private(set) var progressTotal = 0
    @Published private(set) var lastSync: Date?
    @Published private(set) var pairingBusy = false
    @Published var errorMessage: String?

    private(set) var config = ConfigStore.load()
    private var api: ApiClient?
    private var syncTask: Task<Void, Never>?
    private var didStart = false
    private var lastAutoSync = Date.distantPast

    var statusText: String {
        guard pairing != nil else { return "扫描电脑上的二维码，一步完成配对" }
        if syncing { return "正在同步…" }
        guard connected else { return "已配对 · 正在连接电脑…" }
        return remoteActive
            ? "加密隧道已建立 · 文件自动同步"
            : "直连已建立 · 文件在这台 iPhone 和电脑之间自动同步"
    }

    var computerName: String {
        pairing?.name ?? "电脑"
    }

    var linkLabel: String {
        guard pairing != nil else { return "未连接" }
        guard connected else { return "离线" }
        return remoteActive ? "跨网络" : "直连"
    }

    var detailText: String {
        if syncing {
            if progressTotal > 0 {
                return "同步中 \(min(progressDone, progressTotal))/\(progressTotal)"
            }
            return "正在准备同步…"
        }
        if !lastProgressMessage.isEmpty { return lastProgressMessage }
        if let latest = config.pairs.compactMap(\.lastResult).last, !latest.isEmpty {
            return latest
        }
        return ""
    }

    func localPair(for folder: RemoteFolder) -> FolderPair? {
        config.pair(for: folder.id)
    }

    func localPath(for folder: RemoteFolder) -> String {
        config.pair(for: folder.id)?.localPath ?? "尚未选择存放位置"
    }

    // ------------------------------------------------------------ 生命周期

    func start() async {
        guard !didStart else { return }
        didStart = true
        pairing = PairingStore.load()
        if let pairing {
            api = ApiClient(pairing: pairing,
                            deviceId: config.deviceId,
                            deviceName: config.deviceName)
            await refresh()
            await autoSyncIfNeeded()
        }
    }

    func sceneBecameActive() async {
        guard pairing != nil else { return }
        await refresh()
        await autoSyncIfNeeded()
    }

    // ------------------------------------------------------------ 配对

    func pair(_ input: PairingInput) async {
        pairingBusy = true
        defer { pairingBusy = false }
        do {
            let resolved: Pairing
            switch input {
            case .pairing(let pairing):
                resolved = pairing
            case .fetch(let host, let port):
                resolved = try await PairingFetcher.fetch(host: host, port: port)
            }
            try PairingStore.save(resolved)
            await api?.close()
            pairing = resolved
            api = ApiClient(pairing: resolved,
                            deviceId: config.deviceId,
                            deviceName: config.deviceName)
            folders = []
            connected = false
            remoteActive = false
            await refresh()
            await syncAll(manual: false)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func handleURL(_ url: URL) async {
        guard url.scheme?.lowercased() == "netsync" else { return }
        do {
            if let input = try PairingParser.decode(url.absoluteString) {
                await pair(input)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func unpair() async {
        PairingStore.clear()
        await api?.close()
        api = nil
        pairing = nil
        folders = []
        connected = false
        remoteActive = false
        config.pairs = []
        ConfigStore.save(config)
    }

    /// 重新扫码，但保留已选过的本地文件夹；同一个 Mac 的文件夹 id 不变时会继续复用。
    func beginRepair() async {
        PairingStore.clear()
        await api?.close()
        api = nil
        pairing = nil
        folders = []
        connected = false
        remoteActive = false
    }

    func setDeviceName(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        config.deviceName = trimmed
        ConfigStore.save(config)
        if let pairing {
            api = ApiClient(pairing: pairing,
                            deviceId: config.deviceId,
                            deviceName: trimmed)
        }
        objectWillChange.send()
    }

    // ------------------------------------------------------------ 文件夹

    func refresh() async {
        guard let api, let pairing else { return }
        do {
            let name = try await api.ping()
            let remoteFolders = try await api.folders()
            let remoteActive = await api.isRemoteActive
            connected = true
            self.remoteActive = remoteActive
            if !name.isEmpty, name != self.pairing?.name {
                var updated = pairing
                updated.name = name
                self.pairing = updated
                try? PairingStore.save(updated)
            }
            apply(remoteFolders: remoteFolders)
        } catch {
            if folders.isEmpty {
                connected = false
                remoteActive = false
            }
        }
    }

    private func apply(remoteFolders: [RemoteFolder]) {
        let known = Set(remoteFolders.map(\.id))
        config.pairs.removeAll { !known.contains($0.folderId) }
        for folder in remoteFolders where config.pair(for: folder.id) == nil {
            if let url = try? LocalFolder.defaultURL(name: folder.name) {
                config.upsert(FolderPair(folderId: folder.id,
                                         folderName: folder.name,
                                         localPath: url.path,
                                         bookmark: nil,
                                         lastSync: nil,
                                         lastResult: nil))
            }
        }
        ConfigStore.save(config)
        folders = remoteFolders
    }

    func setLocalFolder(_ folder: RemoteFolder, url: URL) async {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let bookmark = try LocalFolder.makeBookmark(for: url)
            var pair = config.pair(for: folder.id)
                ?? FolderPair(folderId: folder.id, folderName: folder.name,
                              localPath: url.path, bookmark: nil,
                              lastSync: nil, lastResult: nil)
            pair.localPath = url.path
            pair.bookmark = bookmark
            config.upsert(pair)
            ConfigStore.save(config)
            objectWillChange.send()
            await syncAll(manual: true)
        } catch {
            errorMessage = "无法保存这个文件夹：\(error.localizedDescription)"
        }
    }

    // ------------------------------------------------------------ 同步

    func syncAll(manual: Bool) async {
        guard !syncing, let api, !folders.isEmpty else { return }
        syncTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runSync(api: api, manual: manual)
        }
        syncTask = task
        await task.value
    }

    private func runSync(api: ApiClient, manual: Bool) async {
        syncing = true
        progressDone = 0
        progressTotal = 0
        defer {
            syncing = false
            lastAutoSync = Date()
        }

        var summaries: [String] = []
        for folder in folders {
            guard let pair = config.pair(for: folder.id) else { continue }
            let resolved: ResolvedFolder
            do {
                resolved = try LocalFolder.resolve(pair)
            } catch {
                summaries.append("\(folder.name)：无法打开本地文件夹")
                continue
            }
            let engine = SyncEngine(api: api, folder: folder, local: resolved,
                                    progress: { [weak self] _, done, total in
                await self?.updateProgress(done: done, total: total)
            })
            do {
                let stats = try await engine.run()
                if let index = config.pairs.firstIndex(where: { $0.folderId == folder.id }) {
                    config.pairs[index].lastSync = Date()
                    config.pairs[index].lastResult = stats.summary
                }
                lastSync = Date()
                summaries.append("\(folder.name)：\(stats.summary)")
            } catch {
                if let index = config.pairs.firstIndex(where: { $0.folderId == folder.id }) {
                    config.pairs[index].lastResult = "失败：\(error.localizedDescription)"
                }
                summaries.append("\(folder.name)：失败 \(error.localizedDescription)")
                if manual {
                    errorMessage = error.localizedDescription
                }
            }
        }
        ConfigStore.save(config)
        lastProgressMessage = summaries.joined(separator: "\n")
        await refresh()
    }

    @Published private(set) var lastProgressMessage = ""

    private func updateProgress(done: Int, total: Int) {
        progressDone = done
        progressTotal = total
    }

    private func autoSyncIfNeeded() async {
        guard connected, !syncing else { return }
        guard Date().timeIntervalSince(lastAutoSync) > 60 else { return }
        await syncAll(manual: false)
    }

    func cancelSync() {
        syncTask?.cancel()
    }
}
