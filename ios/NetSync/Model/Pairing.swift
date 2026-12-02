import Foundation

/// 与 Mac 端配对所需的信息。v4 同时带局域网地址和（可选的）tailcat 隧道地址。
struct Pairing: Codable, Equatable, Sendable {
    var host: String
    var port: Int
    var token: String
    var tunnel: String?
    var remotePort: Int?
    var name: String
    var version: Int?

    var hasTunnel: Bool {
        !(tunnel ?? "").isEmpty
    }

    var tunnelAddress: String {
        tunnel ?? ""
    }

    /// tailcat 服务端把远端端口映射到 Mac 的同步端口；v3 里可能是单独字段。
    var tunnelPort: Int {
        if let remotePort, remotePort > 0 { return remotePort }
        return port
    }

    /// 旧版纯隧道配对会用 127.0.0.1 占位，不能拿去探测局域网。
    var lanHost: String {
        if host == "127.0.0.1" || host == "::1" { return "" }
        return host
    }
}

enum PairingInput: Sendable {
    case pairing(Pairing)
    /// 二维码里只有 Mac 地址（旧格式），需要再访问 /api/pair 换取令牌。
    case fetch(host: String, port: Int)
}

enum PairingError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}

enum PairingParser {
    /// 解析 App 内扫码 / 粘贴得到的内容：二维码 URL、netsync:// 链接或 JSON。
    static func decode(_ raw: String) throws -> PairingInput? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.hasPrefix("{") {
            return .pairing(try pairing(fromJSON: Data(text.utf8)))
        }

        guard let url = URL(string: text), let scheme = url.scheme?.lowercased() else {
            return nil
        }
        if scheme == "netsync" {
            guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.host == "pair",
                  let data = components.queryItems?.first(where: { $0.name == "data" })?.value,
                  let json = data.data(using: .utf8) else {
                throw PairingError.invalid("配对链接不完整")
            }
            return .pairing(try pairing(fromJSON: json))
        }
        guard scheme == "http" || scheme == "https" else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host, !host.isEmpty else {
            return nil
        }
        let items = components.queryItems ?? []
        func value(_ name: String) -> String {
            items.first(where: { $0.name == name })?.value ?? ""
        }
        let token = value("token")
        let port = int(value("port")) ?? components.port ?? 8765
        guard !token.isEmpty else {
            return .fetch(host: host, port: port)
        }
        let tunnel = value("tc")
        return .pairing(Pairing(
            host: host,
            port: port,
            token: token,
            tunnel: tunnel.isEmpty ? nil : tunnel,
            remotePort: int(value("remotePort")) ?? port,
            name: value("name").isEmpty ? "电脑" : value("name"),
            version: int(value("v"))
        ))
    }

    static func pairing(fromJSON data: Data) throws -> Pairing {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw PairingError.invalid("无法识别配对信息")
        }
        let token = string(object["token"])
        let host = string(object["host"])
        let tunnel = string(object["tc"]).isEmpty ? string(object["tunnel"]) : string(object["tc"])
        guard !token.isEmpty else { throw PairingError.invalid("配对信息缺少令牌") }
        guard !host.isEmpty || !tunnel.isEmpty else {
            throw PairingError.invalid("配对信息缺少地址")
        }
        let port = int(object["port"]) ?? int(object["remotePort"]) ?? 8765
        let remotePort = int(object["remotePort"]) ?? port
        let name = string(object["name"]).isEmpty ? "电脑" : string(object["name"])
        return Pairing(
            host: host,
            port: port,
            token: token,
            tunnel: tunnel.isEmpty ? nil : tunnel,
            remotePort: remotePort,
            name: name,
            version: int(object["v"])
        )
    }

    private static func string(_ value: Any?) -> String {
        if let s = value as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
        if let n = value as? NSNumber { return n.stringValue }
        return ""
    }

    private static func int(_ value: Any?) -> Int? {
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s) }
        return nil
    }
}
