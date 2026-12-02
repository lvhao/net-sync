import Foundation

struct RemoteFolder: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var exists: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, exists
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? id
        exists = try c.decodeIfPresent(Bool.self, forKey: .exists)
    }

    init(id: String, name: String, exists: Bool? = nil) {
        self.id = id
        self.name = name
        self.exists = exists
    }
}

struct RemoteFile: Equatable, Sendable {
    var path: String
    var size: Int64
    var mtime: Int64
    var hash: String
}

enum NetSyncError: LocalizedError {
    case notPaired
    case unreachable
    case badToken
    case paused
    case http(Int)
    case tailcatUnavailable
    case transport(String)
    case file(String)

    var errorDescription: String? {
        switch self {
        case .notPaired: return "还没有配对电脑"
        case .unreachable: return "连不上电脑，请确认电脑上的 NetSync 正在运行"
        case .badToken: return "配对已失效，请重新扫码"
        case .paused: return "电脑端已暂停这台设备的同步"
        case .http(let code): return "电脑返回错误（HTTP \(code)）"
        case .tailcatUnavailable: return "这个版本没有内置跨网络组件"
        case .transport(let message): return message
        case .file(let message): return message
        }
    }
}

enum ApiBody: Sendable {
    case none
    case data(Data)
    case file(URL)
}

struct ApiRequest: Sendable {
    var method: String
    var path: String
    var query: [URLQueryItem] = []
    var headers: [String: String] = [:]
    var body: ApiBody = .none

    var target: String {
        guard !query.isEmpty else { return path }
        var components = URLComponents()
        components.path = path
        components.queryItems = query
        return components.string ?? path
    }
}

struct ApiResponse: Sendable {
    var status: Int
    var body: Data

    func checked() throws -> Data {
        switch status {
        case 200..<300: return body
        case 403: throw NetSyncError.badToken
        case 423: throw NetSyncError.paused
        default: throw NetSyncError.http(status)
        }
    }
}
