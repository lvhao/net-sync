import AppKit
import Foundation

/// 「跨网络访问」面板：开启 tailcat 隧道、展示配对二维码与配对信息。
final class RemoteSheetController: NSWindowController, NSWindowDelegate {

    private let getPairing: () -> (token: String, name: String, port: Int)
    private let setEnabled: (Bool) -> Void
    var onClose: (() -> Void)?

    private let statusDot = StatusDot()
    private let statusLabel = NSTextField(labelWithString: "")
    private let toggle = ActionButton("开启跨网络访问", tone: .primary,
                                      target: nil, action: nil, icon: "network", size: 12)
    private let qrView = NSImageView()
    private let copyButton = ActionButton("复制配对信息", tone: .secondary,
                                          target: nil, action: nil, icon: "doc.on.doc", size: 11)
    private let addressLabel = NSTextField(wrappingLabelWithString: "")
    private let noteLabel = NSTextField(wrappingLabelWithString: "")
    private let hintLabel = NSTextField(wrappingLabelWithString: "")

    private var refreshTimer: Timer?
    private var shownSignature = ""
    private var parentWindow: NSWindow?
    private var didClose = false

    init(getPairing: @escaping () -> (token: String, name: String, port: Int),
         setEnabled: @escaping (Bool) -> Void) {
        self.getPairing = getPairing
        self.setEnabled = setEnabled
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 660),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.title = "跨网络访问"
        window.isReleasedWhenClosed = false
        window.backgroundColor = Theme.paper
        super.init(window: window)
        window.delegate = self
        buildUI()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present(on parent: NSWindow) {
        guard let window else { return }
        parentWindow = parent
        refresh()
        parent.beginSheet(window)
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    private func closeSheet() {
        guard let window else { return }
        if let parent = parentWindow, parent.attachedSheet === window {
            parent.endSheet(window)
        }
        window.orderOut(nil)
        finishClose()
    }

    func windowWillClose(_ notification: Notification) {
        finishClose()
    }

    private func finishClose() {
        guard !didClose else { return }
        didClose = true
        refreshTimer?.invalidate()
        refreshTimer = nil
        onClose?()
    }

    // ------------------------------------------------------------ 界面

    private func buildUI() {
        guard let window, let content = window.contentView else { return }
        content.wantsLayer = true
        content.layer?.backgroundColor = Theme.paper.cgColor

        let title = NSTextField(labelWithString: "跨网络访问")
        title.font = Theme.sans(20, .semibold)
        title.textColor = Theme.ink
        title.translatesAutoresizingMaskIntoConstraints = false

        let subtitle = NSTextField(wrappingLabelWithString:
            "手机不在同一个 Wi-Fi 时，通过 WireGuard 数据平面连接。能打洞就直连，打不通自动经 DERP 中继。")
        subtitle.font = Theme.sans(11.5)
        subtitle.textColor = Theme.muted
        subtitle.maximumNumberOfLines = 2
        subtitle.lineBreakMode = .byWordWrapping
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        let header = vstack([title, subtitle], spacing: 5)
        header.setCustomSpacing(7, after: title)

        statusLabel.font = Theme.sans(11, .medium)
        statusLabel.textColor = Theme.muted
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        let statusRow = hstack([statusDot, statusLabel, NSView()], spacing: 7)

        toggle.target = self
        toggle.action = #selector(toggleTapped)

        let divider = NSView()
        divider.wantsLayer = true
        divider.layer?.backgroundColor = Theme.line.cgColor
        divider.translatesAutoresizingMaskIntoConstraints = false
        divider.heightAnchor.constraint(equalToConstant: 1).isActive = true

        qrView.imageScaling = .scaleProportionallyUpOrDown
        qrView.wantsLayer = true
        qrView.layer?.backgroundColor = NSColor.white.cgColor
        qrView.layer?.cornerRadius = 10
        qrView.layer?.borderWidth = 1
        qrView.layer?.borderColor = Theme.line.cgColor
        qrView.layer?.magnificationFilter = .nearest
        qrView.layer?.minificationFilter = .nearest
        qrView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            qrView.widthAnchor.constraint(equalToConstant: 190),
            qrView.heightAnchor.constraint(equalToConstant: 190),
        ])
        let qrBox = NSView()
        qrBox.translatesAutoresizingMaskIntoConstraints = false
        qrBox.addSubview(qrView)
        NSLayoutConstraint.activate([
            qrView.topAnchor.constraint(equalTo: qrBox.topAnchor),
            qrView.bottomAnchor.constraint(equalTo: qrBox.bottomAnchor),
            qrView.centerXAnchor.constraint(equalTo: qrBox.centerXAnchor),
        ])

        copyButton.target = self
        copyButton.action = #selector(copyPairing)
        let copyRow = NSView()
        copyRow.translatesAutoresizingMaskIntoConstraints = false
        copyRow.addSubview(copyButton)
        NSLayoutConstraint.activate([
            copyButton.topAnchor.constraint(equalTo: copyRow.topAnchor),
            copyButton.bottomAnchor.constraint(equalTo: copyRow.bottomAnchor),
            copyButton.centerXAnchor.constraint(equalTo: copyRow.centerXAnchor),
        ])

        addressLabel.font = Theme.mono(8.5)
        addressLabel.textColor = Theme.faint
        addressLabel.isSelectable = true
        addressLabel.maximumNumberOfLines = 0
        addressLabel.lineBreakMode = .byCharWrapping
        addressLabel.translatesAutoresizingMaskIntoConstraints = false

        hintLabel.font = Theme.sans(11)
        hintLabel.textColor = Theme.muted
        hintLabel.maximumNumberOfLines = 0
        hintLabel.lineBreakMode = .byWordWrapping
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        hintLabel.stringValue = """
        手机打开「内网同步」→ 点「粘贴配对信息」，或直接用 App 内的扫码。
        首次连接需要几秒，之后和局域网同步一样自动进行。
        """

        noteLabel.font = Theme.sans(9.5)
        noteLabel.textColor = Theme.faint
        noteLabel.maximumNumberOfLines = 0
        noteLabel.lineBreakMode = .byWordWrapping
        noteLabel.translatesAutoresizingMaskIntoConstraints = false
        noteLabel.stringValue = """
        配对信息包含密钥，等同于密码，请只发给自己。设备地址首次生成后保持不变。
        中继节点在海外，速度取决于网络；仅支持 arm64 Android。
        """

        let close = ActionButton("完成", tone: .secondary, target: self,
                                 action: #selector(closeTapped), size: 11)
        let footer = hstack([NSView(), close], spacing: 0)

        let stack = vstack([header, statusRow, toggle, divider, qrBox,
                            copyRow, addressLabel, hintLabel, noteLabel, footer],
                           spacing: 12)
        stack.setCustomSpacing(16, after: header)
        stack.setCustomSpacing(8, after: statusRow)
        stack.setCustomSpacing(4, after: toggle)
        stack.setCustomSpacing(16, after: divider)
        stack.setCustomSpacing(8, after: qrBox)
        stack.setCustomSpacing(6, after: copyRow)
        stack.setCustomSpacing(16, after: addressLabel)
        stack.setCustomSpacing(8, after: hintLabel)
        stack.setCustomSpacing(8, after: noteLabel)
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: content.bottomAnchor, constant: -20),
            header.widthAnchor.constraint(equalTo: stack.widthAnchor),
            statusRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            divider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            qrBox.widthAnchor.constraint(equalTo: stack.widthAnchor),
            copyRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
            addressLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            hintLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            noteLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
            footer.widthAnchor.constraint(equalTo: stack.widthAnchor),
            toggle.widthAnchor.constraint(greaterThanOrEqualToConstant: 170),
        ])
    }

    private func vstack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private func hstack(_ views: [NSView], spacing: CGFloat) -> NSStackView {
        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = spacing
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    // ------------------------------------------------------------ 刷新

    private func refresh() {
        let tunnel = TailcatTunnel.shared
        var title = "开启跨网络访问"
        var canToggle = tunnel.binaryURL != nil
        var color = Theme.faint
        var statusText = "未开启"

        switch tunnel.status {
        case .unavailable:
            statusText = "此 App 未内置 tailcat 组件"
            title = "缺少 tailcat 组件"
            canToggle = false
            color = Theme.faint
        case .off:
            statusText = "未开启 · 开启后会生成固定的设备地址"
            title = "开启跨网络访问"
            color = Theme.faint
        case .starting:
            statusText = "正在启动，连接 DERP 中继…"
            title = "取消启动"
            color = Theme.amber
        case .ready:
            statusText = "已就绪 · 等待手机连接"
            title = "关闭跨网络访问"
            color = Theme.ok
        case .failed(let message):
            statusText = "启动失败：\(message)"
            title = "重试"
            color = Theme.danger
        }

        let ready = tunnel.address != nil
        let pairing = getPairing()
        let payload = ready ? RemoteSheetController.pairingPayload(
            tc: tunnel.address ?? "", token: pairing.token,
            name: pairing.name, port: pairing.port) : ""
        let signature = "\(tunnel.address ?? "")|\(pairing.token)|\(pairing.port)|\(pairing.name)"
        if !payload.isEmpty, signature != shownSignature {
            shownSignature = signature
            qrView.image = qrImage(payload)
        } else if payload.isEmpty {
            qrView.image = nil
            shownSignature = ""
        }

        statusDot.tint(color)
        if statusLabel.stringValue != statusText {
            statusLabel.stringValue = statusText
        }
        let labelColor = color == Theme.faint ? Theme.muted : color
        if statusLabel.textColor != labelColor {
            statusLabel.textColor = labelColor
        }

        toggle.setTitle(title)
        if toggle.isEnabled != canToggle { toggle.isEnabled = canToggle }

        if copyButton.isEnabled != !payload.isEmpty {
            copyButton.isEnabled = !payload.isEmpty
        }
        let addressText = ready
            ? "设备地址  \(tunnel.address ?? "")"
            : (tunnel.binaryURL == nil
               ? "构建前先安装 tailcat：brew install tailcat，然后重新运行 ./build-mac.sh"
               : "开启后会显示固定地址；同一地址重启后仍然有效")
        if addressLabel.stringValue != addressText {
            addressLabel.stringValue = addressText
        }
        if hintLabel.isHidden != !ready {
            hintLabel.isHidden = !ready
        }
    }

    private static func pairingPayload(tc: String, token: String, name: String,
                                       port: Int) -> String {
        guard !tc.isEmpty, !token.isEmpty else { return "" }
        let object: [String: Any] = [
            "v": 3, "app": "NetSync", "name": name, "tc": tc,
            "token": token, "port": port,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.sortedKeys]) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    // ------------------------------------------------------------ 动作

    @objc private func toggleTapped() {
        let tunnel = TailcatTunnel.shared
        guard tunnel.binaryURL != nil else { return }
        if case .failed = tunnel.status {
            setEnabled(true)
        } else if tunnel.isEnabled {
            setEnabled(false)
        } else {
            setEnabled(true)
        }
        refresh()
    }

    @objc private func copyPairing() {
        guard let address = TailcatTunnel.shared.address else { return }
        let pairing = getPairing()
        let payload = RemoteSheetController.pairingPayload(
            tc: address, token: pairing.token, name: pairing.name, port: pairing.port)
        guard !payload.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(payload, forType: .string)
        copyButton.setTitle("已复制")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
            self?.copyButton.setTitle("复制配对信息")
        }
    }

    @objc private func closeTapped() {
        closeSheet()
    }
}
