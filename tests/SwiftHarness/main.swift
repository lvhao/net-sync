import Foundation

// 无 GUI 的测试入口：用真实 SwiftServer 起一个服务，供 curl / 虚拟手机脚本验证。
//
//   swiftc -O macapp/app.swift macapp/server.swift macapp/syncpath.swift \
//     macapp/hashcache.swift tests/SwiftHarness/main.swift -o /tmp/netsync-harness
//   NETSYNC_STATE_DIR=$(mktemp -d) NETSYNC_TEST_FOLDER=/tmp/folder \
//     NETSYNC_TEST_PORT=8899 NETSYNC_TEST_TOKEN=test-token /tmp/netsync-harness
//
// 必需环境变量：NETSYNC_TEST_FOLDER / NETSYNC_TEST_PORT / NETSYNC_TEST_TOKEN。
// 状态目录由 app.swift 的 NETSYNC_STATE_DIR 覆盖，避免写用户真实 config.json。

func envValue(_ key: String) -> String? {
    guard let value = ProcessInfo.processInfo.environment[key], !value.isEmpty else { return nil }
    return value
}

guard let folderPath = envValue("NETSYNC_TEST_FOLDER"),
      let portText = envValue("NETSYNC_TEST_PORT"),
      let port = UInt16(portText),
      let token = envValue("NETSYNC_TEST_TOKEN") else {
    FileHandle.standardError.write(Data(
        "usage: NETSYNC_STATE_DIR=... NETSYNC_TEST_FOLDER=... NETSYNC_TEST_PORT=... NETSYNC_TEST_TOKEN=... harness\n"
            .utf8))
    exit(2)
}

try? FileManager.default.createDirectory(atPath: folderPath, withIntermediateDirectories: true)

let folderId = envValue("NETSYNC_TEST_FOLDER_ID") ?? "f1"
let initialState = SyncState(
    token: token,
    port: Int(port),
    folders: [Folder(id: folderId, name: "test", path: folderPath, enabled: true)],
    peers: [:],
    paused: nil)

let server = SwiftServer()
guard server.start(state: initialState, port: port) else {
    FileHandle.standardError.write(Data("failed to start listener on port \(port)\n".utf8))
    exit(1)
}

print("READY \(port)")
fflush(stdout)
dispatchMain()
