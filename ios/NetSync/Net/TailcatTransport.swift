import Foundation

#if canImport(TailcatKit)
import TailcatKit

/// 在 App 进程内运行 tailcat，不需要子进程；每次请求新建一条 TCP 连接。
actor TailcatTransport: ApiTransport {
    private let address: TailcatAddress
    private let port: UInt16
    private var client: TailcatClient?

    init(address: String, port: Int) throws {
        guard let parsed = TailcatAddress(rawValue: address) else {
            throw NetSyncError.file("跨网络地址无效")
        }
        guard port > 0, port <= 65_535 else {
            throw NetSyncError.file("跨网络端口无效")
        }
        self.address = parsed
        self.port = UInt16(port)
    }

    func execute(_ request: ApiRequest) async throws -> ApiResponse {
        let connection = try await open()
        do {
            let response = try await perform(request, on: connection, downloadTo: nil)
            await connection.close()
            return response
        } catch {
            await connection.close()
            throw map(error)
        }
    }

    func download(_ request: ApiRequest, to destination: URL) async throws {
        let connection = try await open()
        do {
            _ = try await perform(request, on: connection, downloadTo: destination)
            await connection.close()
        } catch {
            await connection.close()
            throw map(error)
        }
    }

    func close() async {
        if let client {
            await client.close()
            self.client = nil
        }
    }

    private func open() async throws -> Connection {
        let client = try await ensureClient()
        do {
            return try await client.connect(port: port, timeout: .seconds(45))
        } catch {
            throw map(error)
        }
    }

    private func ensureClient() async throws -> TailcatClient {
        if let client { return client }
        do {
            let client = try TailcatClient(address: address)
            self.client = client
            return client
        } catch {
            throw map(error)
        }
    }

    /// 同一个函数处理 JSON 响应和文件下载：先读 HTTP 头，再按需要写文件。
    private func perform(_ request: ApiRequest, on connection: Connection,
                         downloadTo destination: URL?) async throws -> ApiResponse {
        let header = try buildHeader(request)
        try await connection.send(header, timeout: .seconds(30))

        switch request.body {
        case .none:
            break
        case .data(let data):
            if !data.isEmpty {
                try await connection.send(data, timeout: .seconds(60))
            }
        case .file(let url):
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                try await connection.send(chunk, timeout: .seconds(60))
            }
        }
        try await connection.closeWrite(timeout: .seconds(30))

        var buffer = Data()
        var headerEnd: Int?
        var status = 0
        while headerEnd == nil {
            let chunk = try await connection.receive(maxLength: 65_536, timeout: .seconds(180))
            if chunk.isEmpty { throw NetSyncError.file("电脑提前断开了连接") }
            buffer.append(chunk)
            if let range = buffer.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = range.upperBound
                status = try parseStatus(buffer[..<range.lowerBound])
            } else if buffer.count > 64 * 1024 {
                throw NetSyncError.file("电脑返回了异常响应")
            }
        }
        guard let bodyStart = headerEnd else {
            throw NetSyncError.file("电脑返回了异常响应")
        }

        if let destination {
            guard status == 200 else {
                throw status == 403 ? NetSyncError.badToken
                    : status == 423 ? NetSyncError.paused
                    : NetSyncError.http(status)
            }
            let part = destination.appendingPathExtension("part")
            let parent = destination.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: part.path) {
                try FileManager.default.removeItem(at: part)
            }
            FileManager.default.createFile(atPath: part.path, contents: nil)
            let handle = try FileHandle(forWritingTo: part)
            do {
                let leftover = buffer[bodyStart...]
                if !leftover.isEmpty {
                    try handle.write(contentsOf: leftover)
                }
                while true {
                    let chunk = try await connection.receive(maxLength: 256 * 1024,
                                                             timeout: .seconds(180))
                    if chunk.isEmpty { break }
                    try handle.write(contentsOf: chunk)
                }
                try handle.close()
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: part)
                throw error
            }
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: part, to: destination)
            return ApiResponse(status: 200, body: Data())
        }

        var body = Data(buffer[bodyStart...])
        while true {
            let chunk = try await connection.receive(maxLength: 256 * 1024, timeout: .seconds(180))
            if chunk.isEmpty { break }
            body.append(chunk)
        }
        return ApiResponse(status: status, body: body)
    }

    private func buildHeader(_ request: ApiRequest) throws -> Data {
        let bodyLength: Int64
        switch request.body {
        case .none:
            bodyLength = -1
        case .data(let data):
            bodyLength = Int64(data.count)
        case .file(let url):
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize else {
                throw NetSyncError.file("无法读取 \(url.lastPathComponent)")
            }
            bodyLength = Int64(size)
        }

        var head = "\(request.method) \(request.target) HTTP/1.1\r\n"
        head += "Host: netsync\r\n"
        for (key, value) in request.headers {
            head += "\(key): \(value)\r\n"
        }
        if bodyLength >= 0 {
            head += "Content-Length: \(bodyLength)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        guard let data = head.data(using: .utf8) else {
            throw NetSyncError.file("无法生成请求")
        }
        return data
    }

    private func parseStatus(_ header: Data) throws -> Int {
        let text = String(decoding: header, as: UTF8.self)
        guard let first = text.split(separator: "\r\n").first else {
            throw NetSyncError.file("电脑返回了异常响应")
        }
        let parts = first.split(separator: " ")
        guard parts.count >= 2, let status = Int(parts[1]) else {
            throw NetSyncError.file("电脑返回了异常响应")
        }
        return status
    }

    private func map(_ error: Error) -> Error {
        if let error = error as? NetSyncError { return error }
        if error is CancellationError { return NetSyncError.file("已取消") }
        if let error = error as? TailcatError {
            switch error {
            case .timeout: return NetSyncError.transport("跨网络连接超时")
            default: return NetSyncError.transport("跨网络连接失败：\(error)")
            }
        }
        return NetSyncError.transport("跨网络连接失败：\(error.localizedDescription)")
    }
}
#else
/// 没链接 TailcatKit 时（例如在 macOS 上做语法检查）只保留占位实现。
struct TailcatTransport: ApiTransport {
    init(address: String, port: Int) throws {
        throw NetSyncError.tailcatUnavailable
    }

    func execute(_ request: ApiRequest) async throws -> ApiResponse {
        throw NetSyncError.tailcatUnavailable
    }

    func download(_ request: ApiRequest, to destination: URL) async throws {
        throw NetSyncError.tailcatUnavailable
    }

    func close() async {}
}
#endif
