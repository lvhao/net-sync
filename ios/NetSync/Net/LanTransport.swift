import Foundation
import Network

protocol ApiTransport: Sendable {
    func execute(_ request: ApiRequest) async throws -> ApiResponse
    func download(_ request: ApiRequest, to destination: URL) async throws
    func close() async
}

/// 局域网直连：标准 URLSession，HTTP 明文只用于本地网络。
struct LanTransport: ApiTransport {
    let host: String
    let port: Int
    private let session: URLSession

    init(host: String, port: Int) {
        let clean = HostFormat.clean(host)
        self.host = clean
        self.port = port
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    func execute(_ request: ApiRequest) async throws -> ApiResponse {
        let urlRequest = try makeRequest(request, timeout: 180)
        do {
            if case .file(let file) = request.body {
                let (data, response) = try await session.upload(for: urlRequest, fromFile: file)
                return ApiResponse(status: httpStatus(response), body: data)
            }
            let (data, response) = try await session.data(for: urlRequest)
            return ApiResponse(status: httpStatus(response), body: data)
        } catch let error as URLError {
            throw Self.map(error)
        }
    }

    func download(_ request: ApiRequest, to destination: URL) async throws {
        var urlRequest = try makeRequest(request, timeout: 180)
        urlRequest.httpMethod = "GET"
        do {
            let (temp, response) = try await session.download(for: urlRequest)
            let status = httpStatus(response)
            guard status == 200 else {
                try? FileManager.default.removeItem(at: temp)
                throw status == 403 ? NetSyncError.badToken
                    : status == 423 ? NetSyncError.paused
                    : NetSyncError.http(status)
            }
            let parent = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: temp, to: destination)
        } catch let error as URLError {
            throw Self.map(error)
        }
    }

    func close() async {
        session.invalidateAndCancel()
    }

    private func makeRequest(_ request: ApiRequest, timeout: TimeInterval) throws -> URLRequest {
        var components = URLComponents()
        components.scheme = "http"
        components.host = host
        components.port = port
        components.path = request.path
        if !request.query.isEmpty {
            components.queryItems = request.query
        }
        guard let url = components.url else { throw NetSyncError.file("地址无效") }
        var urlRequest = URLRequest(url: url, timeoutInterval: timeout)
        urlRequest.httpMethod = request.method
        for (key, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: key)
        }
        switch request.body {
        case .none:
            break
        case .data(let data):
            urlRequest.httpBody = data
        case .file:
            break // upload(for:fromFile:) 会带上文件并设置 Content-Length
        }
        return urlRequest
    }

    private func httpStatus(_ response: URLResponse) -> Int {
        (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private static func map(_ error: URLError) -> NetSyncError {
        switch error.code {
        case .cancelled: return .file("已取消")
        default: return .unreachable
        }
    }
}

/// iOS 的 URLComponents 有时会把 IPv6 主机保留成 [::1]，Network 框架不需要方括号。
enum HostFormat {
    static func clean(_ host: String) -> String {
        if host.hasPrefix("["), host.hasSuffix("]") {
            return String(host.dropFirst().dropLast())
        }
        return host
    }
}

/// 1.5 秒 TCP 探测：用来决定这次走局域网还是隧道，避免每个请求都等超时。
enum LanProbe {
    static func reachable(host: String, port: Int, timeout: TimeInterval = 1.5) async -> Bool {
        let host = HostFormat.clean(host)
        guard !host.isEmpty, host != "127.0.0.1", host != "::1",
              port > 0, port <= 65_535,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return false
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let once = Once()
        return await withCheckedContinuation { continuation in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.run {
                        continuation.resume(returning: true)
                        connection.cancel()
                    }
                case .failed, .cancelled:
                    once.run { continuation.resume(returning: false) }
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                once.run {
                    continuation.resume(returning: false)
                    connection.cancel()
                }
            }
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        if done {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        body()
    }
}
