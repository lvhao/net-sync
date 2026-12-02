import Foundation
#if os(iOS)
import UIKit
#endif

struct FolderPair: Codable, Identifiable, Equatable, Sendable {
    var folderId: String
    var folderName: String
    var localPath: String
    var bookmark: Data?
    var lastSync: Date?
    var lastResult: String?

    var id: String { folderId }
}

struct AppConfig: Codable, Sendable {
    var deviceId: String
    var deviceName: String
    var pairs: [FolderPair]
}

enum ConfigStore {
    private static let key = "netsync.config"

    static func load() -> AppConfig {
        if let data = UserDefaults.standard.data(forKey: key),
           let config = try? JSONDecoder().decode(AppConfig.self, from: data) {
            return config
        }
        return AppConfig(deviceId: makeDeviceId(), deviceName: defaultDeviceName(), pairs: [])
    }

    static func save(_ config: AppConfig) {
        guard let data = try? JSONEncoder().encode(config) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func makeDeviceId() -> String {
        "ios-" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    static func defaultDeviceName() -> String {
        #if os(iOS)
        let name = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "iPhone" : name
        #else
        return Host.current().localizedName ?? "iPhone"
        #endif
    }
}

extension AppConfig {
    func pair(for folderId: String) -> FolderPair? {
        pairs.first { $0.folderId == folderId }
    }

    mutating func upsert(_ pair: FolderPair) {
        if let index = pairs.firstIndex(where: { $0.folderId == pair.folderId }) {
            pairs[index] = pair
        } else {
            pairs.append(pair)
        }
    }

    mutating func remove(folderId: String) {
        pairs.removeAll { $0.folderId == folderId }
    }
}
