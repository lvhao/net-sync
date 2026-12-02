import Foundation

/// 同一套配对信息里可能同时有局域网地址和隧道地址。
/// 先快速探测局域网，不通再走 tailcat；选择结果缓存 30 秒。
actor ApiClient {
    private enum Mode {
        case unknown
        case lan
        case remote
    }

    private let pairing: Pairing
    private let deviceId: String
    private let deviceName: String
    private let transportTTL: TimeInterval = 30

    private var mode: Mode = .unknown
    private var lastProbe = Date.distantPast
    private var lanTransport: LanTransport?
    private var remoteTransport: TailcatTransport?

    init(pairing: Pairing, deviceId: String, deviceName: String) {
        self.pairing = pairing
        self.deviceId = deviceId
        self.deviceName = deviceName
    }

    var isRemoteActive: Bool {
        mode == .remote
    }

    func close() async {
        await remoteTransport?.close()
        await lanTransport?.close()
        lanTransport = nil
        remoteTransport = nil
    }

    // ------------------------------------------------------------ 业务接口

    func ping() async throws -> String {
        let data = try await getJSON(path: "/api/ping")
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return object?["name"] as? String ?? "电脑"
    }

    func folders() async throws -> [RemoteFolder] {
        struct Wrapper: Decodable { let folders: [RemoteFolder] }
        let data = try await getJSON(path: "/api/folders")
        do {
            return try JSONDecoder().decode(Wrapper.self, from: data).folders
        } catch {
            throw NetSyncError.file("文件夹列表格式错误")
        }
    }

    func manifest(folderId: String) async throws -> [RemoteFile] {
        struct FileDTO: Decodable {
            let p: String
            let s: Int64
            let m: Int64
            let h: String
        }
        struct Wrapper: Decodable { let files: [FileDTO] }
        let data = try await getJSON(path: "/api/manifest",
                                     query: [URLQueryItem(name: "folder", value: folderId)])
        do {
            return try JSONDecoder().decode(Wrapper.self, from: data).files.map {
                RemoteFile(path: $0.p, size: $0.s, mtime: $0.m, hash: $0.h)
            }
        } catch {
            throw NetSyncError.file("文件列表格式错误")
        }
    }

    func download(folderId: String, path: String, to destination: URL) async throws {
        let request = baseRequest(method: "GET", path: "/api/file", query: [
            URLQueryItem(name: "folder", value: folderId),
            URLQueryItem(name: "p", value: path),
        ])
        try await performDownload(request, to: destination)
    }

    func upload(folderId: String, path: String, from source: URL, mtime: Int64) async throws {
        var request = baseRequest(method: "PUT", path: "/api/file", query: [
            URLQueryItem(name: "folder", value: folderId),
            URLQueryItem(name: "p", value: path),
        ])
        request.headers["Content-Type"] = "application/octet-stream"
        request.headers["X-Mtime"] = String(mtime)
        request.body = .file(source)
        let response = try await executeWithRetry(request)
        _ = try response.checked()
    }

    func delete(folderId: String, path: String) async throws {
        let request = baseRequest(method: "DELETE", path: "/api/file", query: [
            URLQueryItem(name: "folder", value: folderId),
            URLQueryItem(name: "p", value: path),
        ])
        let response = try await executeWithRetry(request)
        _ = try response.checked()
    }

    // ------------------------------------------------------------ 请求与选路

    private func getJSON(path: String, query: [URLQueryItem] = []) async throws -> Data {
        let response = try await executeWithRetry(baseRequest(method: "GET", path: path,
                                                              query: query))
        return try response.checked()
    }

    private func baseRequest(method: String, path: String,
                             query: [URLQueryItem]) -> ApiRequest {
        ApiRequest(method: method, path: path, query: query, headers: [
            "X-Sync-Token": pairing.token,
            "X-Device-Id": deviceId,
            "X-Device-Name": deviceName,
        ])
    }

    private func executeWithRetry(_ request: ApiRequest) async throws -> ApiResponse {
        do {
            return try await executeOnce(request)
        } catch {
            guard isRetryable(error) else { throw error }
            resetSelection()
            return try await executeOnce(request)
        }
    }

    private func executeOnce(_ request: ApiRequest) async throws -> ApiResponse {
        let transport = try await currentTransport()
        return try await transport.execute(request)
    }

    private func performDownload(_ request: ApiRequest, to destination: URL) async throws {
        do {
            try await downloadOnce(request, to: destination)
        } catch {
            guard isRetryable(error) else { throw error }
            resetSelection()
            try await downloadOnce(request, to: destination)
        }
    }

    private func downloadOnce(_ request: ApiRequest, to destination: URL) async throws {
        let transport = try await currentTransport()
        try await transport.download(request, to: destination)
    }

    private func currentTransport() async throws -> ApiTransport {
        if !pairing.hasTunnel {
            mode = .lan
            return lan()
        }

        let now = Date()
        if now.timeIntervalSince(lastProbe) < transportTTL {
            switch mode {
            case .remote:
                return try remote()
            case .lan:
                return lan()
            case .unknown:
                break
            }
        }

        if await LanProbe.reachable(host: pairing.lanHost, port: pairing.port) {
            mode = .lan
            lastProbe = now
            return lan()
        }
        mode = .remote
        lastProbe = now
        return try remote()
    }

    private func lan() -> LanTransport {
        if let lanTransport { return lanTransport }
        let transport = LanTransport(host: pairing.host, port: pairing.port)
        lanTransport = transport
        return transport
    }

    private func remote() throws -> TailcatTransport {
        if let remoteTransport { return remoteTransport }
        let transport = try TailcatTransport(address: pairing.tunnelAddress,
                                             port: pairing.tunnelPort)
        remoteTransport = transport
        return transport
    }

    private func resetSelection() {
        mode = .unknown
        lastProbe = .distantPast
    }

    private func isRetryable(_ error: Error) -> Bool {
        guard let error = error as? NetSyncError else { return false }
        switch error {
        case .unreachable, .transport:
            return true
        default:
            return false
        }
    }
}

/// 旧二维码只带 Mac 地址时，先用局域网换回 v4 配对信息。
enum PairingFetcher {
    static func fetch(host: String, port: Int) async throws -> Pairing {
        let transport = LanTransport(host: host, port: port)
        let response: ApiResponse
        do {
            response = try await transport.execute(
                ApiRequest(method: "GET", path: "/api/pair"))
        } catch {
            await transport.close()
            throw error
        }
        await transport.close()
        let data = try response.checked()
        return try PairingParser.pairing(fromJSON: data)
    }
}
