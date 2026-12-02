import Darwin
import Foundation

/// 跨网络传输：把 tailcat 作为子进程运行，把本机的同步端口挂到
/// Tailscale 的数据平面上（WireGuard + NAT 穿透 + DERP 中继），
/// 不使用 Tailscale 账号或控制平面。
///
/// tailcat 地址本身就是凭据（内含预共享密钥），所以本文件只把地址
/// 交给界面和 QR，不写日志。
enum TailcatStatus: Equatable {
    case unavailable
    case off
    case starting
    case ready(String)
    case failed(String)
}

enum TailcatError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

final class TailcatTunnel {

    static let shared = TailcatTunnel()

    /// 独立于用户可能已有的 tailcat 默认身份，避免互相影响。
    static let keyName = "netsync"

    private(set) var status: TailcatStatus
    /// tailcat 可执行文件；为 nil 表示构建时没有内置。
    let binaryURL: URL?

    private var process: Process?
    private var desired = false
    private var port: UInt16 = 8765
    private var restartAttempts = 0
    private var restartWork: DispatchWorkItem?
    private var starting = false
    private var generation = 0
    private var stdoutBuffer = ""
    private var stderrLines: [String] = []
    private let addressLock = NSLock()
    private var _currentAddress: String?

    private init() {
        binaryURL = TailcatTunnel.locateBinary()
        status = binaryURL == nil ? .unavailable : .off
    }

    var isEnabled: Bool { desired }

    /// 线程安全的当前隧道地址，服务端 /api/pair 也会读取。
    var currentAddress: String? {
        addressLock.lock()
        defer { addressLock.unlock() }
        return _currentAddress
    }

    var address: String? { currentAddress }

    // ------------------------------------------------------------ 开关

    /// 只能在主线程调用。
    func setEnabled(_ enabled: Bool, port: UInt16) {
        let portChanged = self.port != port
        self.port = port

        if enabled {
            if desired && (process != nil || starting) && !portChanged { return }
            desired = true
            restartAttempts = 0
            if portChanged {
                generation += 1
                starting = false
                stopProcess(announce: false)
            }
            start()
        } else {
            desired = false
            generation += 1
            starting = false
            restartWork?.cancel()
            restartWork = nil
            stopProcess(announce: true)
        }
    }

    func stop() {
        desired = false
        generation += 1
        starting = false
        restartWork?.cancel()
        restartWork = nil
        stopProcess(announce: false)
    }

    // ------------------------------------------------------------ 启动

    private func start() {
        guard desired, process == nil, !starting else { return }
        guard let binary = binaryURL else {
            update(.unavailable)
            return
        }
        starting = true
        let gen = generation
        update(.starting)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                try self.ensureKey(binary: binary)
            } catch {
                DispatchQueue.main.async {
                    guard self.generation == gen else { return }
                    self.starting = false
                    guard self.desired else { return }
                    self.update(.failed(error.localizedDescription))
                }
                return
            }
            DispatchQueue.main.async {
                guard self.generation == gen else { return }
                self.starting = false
                guard self.desired, self.process == nil else { return }
                self.launch(binary: binary)
            }
        }
    }

    private func launch(binary: URL) {
        killStaleProcess(binary: binary)

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = [
            "serve", "--json", "--full-address",
            "--key=\(TailcatTunnel.keyPath.path)",
            "\(port):127.0.0.1:\(port)",
        ]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        stdoutBuffer = ""
        stderrLines = []

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.consumeStdout(text) }
        }
        err.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.consumeStderr(text) }
        }
        proc.terminationHandler = { [weak self] exited in
            DispatchQueue.main.async { self?.processExited(code: exited.terminationStatus) }
        }

        do {
            try proc.run()
        } catch {
            update(.failed("无法启动跨网络组件：\(error.localizedDescription)"))
            return
        }
        process = proc
        writePID(proc.processIdentifier)
    }

    private func stopProcess(announce: Bool) {
        restartAttempts = 0
        if let proc = process {
            proc.terminationHandler = nil
            if let pipe = proc.standardOutput as? Pipe {
                pipe.fileHandleForReading.readabilityHandler = nil
            }
            if let pipe = proc.standardError as? Pipe {
                pipe.fileHandleForReading.readabilityHandler = nil
            }
            proc.terminate()
        }
        process = nil
        stdoutBuffer = ""
        removePID()
        if announce { update(.off) }
    }

    private func processExited(code: Int32) {
        guard process != nil else { return }
        process = nil
        removePID()
        guard desired else {
            update(.off)
            return
        }
        restartAttempts += 1
        if restartAttempts <= 5 {
            update(.starting)
            let work = DispatchWorkItem { [weak self] in self?.start() }
            restartWork?.cancel()
            restartWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        } else {
            update(.failed("跨网络组件反复退出（\(code)）：\(lastError())"))
        }
    }

    // ------------------------------------------------------------ 输出

    private func consumeStdout(_ text: String) {
        stdoutBuffer += text
        while let index = stdoutBuffer.firstIndex(of: "\n") {
            let line = String(stdoutBuffer[..<index]).trimmingCharacters(in: .whitespaces)
            stdoutBuffer.removeSubrange(...index)
            handleStdoutLine(line)
        }
        if stdoutBuffer.count > 64 * 1024 { stdoutBuffer = "" }
    }

    private func handleStdoutLine(_ line: String) {
        guard line.hasPrefix("{"),
              let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let address = object["listenAddr"] as? String,
              address.hasPrefix("tc") else { return }
        restartAttempts = 0
        update(.ready(address))
    }

    private func consumeStderr(_ text: String) {
        // 人类可读的输出里也含完整地址，只保留最近几行用于报错，且做脱敏。
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            stderrLines.append(String(line))
        }
        if stderrLines.count > 20 { stderrLines.removeFirst(stderrLines.count - 20) }
    }

    private func lastError() -> String {
        let text = stderrLines.suffix(4).joined(separator: " ")
        let cleaned = TailcatTunnel.redact(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "未知错误" : String(cleaned.prefix(220))
    }

    // ------------------------------------------------------------ 密钥

    private func ensureKey(binary: URL) throws {
        let path = TailcatTunnel.keyPath
        if FileManager.default.fileExists(atPath: path.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: path.path)
            return
        }
        try? FileManager.default.createDirectory(at: path.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)

        let proc = Process()
        proc.executableURL = binary
        proc.arguments = ["genkey", "--key=\(path.path)", "--fixed-region"]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()

        let deadline = Date().addingTimeInterval(45)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
        }
        if proc.isRunning {
            proc.terminate()
            throw TailcatError.message("生成跨网络身份超时，请检查网络后重试")
        }
        if proc.terminationStatus != 0 {
            // 另一个实例可能刚好创建了同一个密钥。
            if FileManager.default.fileExists(atPath: path.path) { return }
            let data = err.fileHandleForReading.readDataToEndOfFile()
            let message = String(decoding: data, as: UTF8.self)
            throw TailcatError.message("生成跨网络身份失败：\(TailcatTunnel.redact(message))")
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: path.path)
    }

    private static var keyPath: URL {
        stateDir.appendingPathComponent("tailcat/\(keyName).private.json")
    }

    // ------------------------------------------------------------ 工具

    private func update(_ newStatus: TailcatStatus) {
        status = newStatus
        addressLock.lock()
        if case .ready(let address) = newStatus {
            _currentAddress = address
        } else {
            _currentAddress = nil
        }
        addressLock.unlock()
    }

    /// 应用被强杀时子进程可能残留；启动前清理自己留下的 tailcat 实例。
    private func killStaleProcess(binary: URL) {
        let pidURL = stateDir.appendingPathComponent("tailcat.pid")
        defer { try? FileManager.default.removeItem(at: pidURL) }
        if let text = try? String(contentsOf: pidURL, encoding: .utf8),
           let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            killIfOurs(pid, binary: binary)
        }
        // PID 文件可能在异常退出时丢失，再按命令行找一遍。
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", "Resources/bin/tailcat serve .*netsync.private.json"]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = Pipe()
        do {
            try pgrep.run()
        } catch {
            return
        }
        pgrep.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            if let pid = pid_t(line.trimmingCharacters(in: .whitespaces)) {
                killIfOurs(pid, binary: binary)
            }
        }
    }

    private func killIfOurs(_ pid: pid_t, binary: URL) {
        guard pid > 1 else { return }
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0, String(cString: buffer) == binary.path else { return }
        kill(pid, SIGTERM)
    }

    private func writePID(_ pid: pid_t) {
        try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try? "\(pid)\n".write(to: stateDir.appendingPathComponent("tailcat.pid"),
                             atomically: true, encoding: .utf8)
    }

    private func removePID() {
        try? FileManager.default.removeItem(at: stateDir.appendingPathComponent("tailcat.pid"))
    }

    private static func locateBinary() -> URL? {
        var candidates: [URL] = []
        if let override = ProcessInfo.processInfo.environment["NETSYNC_TAILCAT"],
           !override.isEmpty {
            candidates.append(URL(fileURLWithPath: override))
        }
        if let bundled = Bundle.main.url(forResource: "tailcat", withExtension: nil,
                                         subdirectory: "bin") {
            candidates.append(bundled)
        }
        candidates.append(bundleDir().appendingPathComponent("Resources/bin/tailcat"))
        candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/tailcat"))
        candidates.append(URL(fileURLWithPath: "/usr/local/bin/tailcat"))
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    static func redact(_ text: String) -> String {
        let pattern = "tc[A-Za-z0-9_-]{16,}"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, range: range, withTemplate: "tc…")
    }
}
