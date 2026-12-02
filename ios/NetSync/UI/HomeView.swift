import SwiftUI
import UniformTypeIdentifiers

struct HomeView: View {
    @EnvironmentObject private var model: AppModel
    @State private var pickerFolder: RemoteFolder?
    @State private var showPicker = false
    @State private var showSettings = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                status
                deviceCard.padding(.top, 20)
                actions.padding(.top, 14)
                lastSync.padding(.top, 10)
                progress.padding(.top, 14)
                foldersHeader.padding(.top, 26)
                folderList.padding(.top, 12)
                detail.padding(.top, 12)
                footer.padding(.top, 24)
            }
            .padding(.horizontal, 22)
            .padding(.top, 30)
            .padding(.bottom, 34)
        }
        .background(Theme.paper)
        .refreshable {
            await model.refresh()
            await model.syncAll(manual: false)
        }
        .fileImporter(isPresented: $showPicker,
                      allowedContentTypes: [.folder],
                      allowsMultipleSelection: false) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first, let folder = pickerFolder else { return }
                Task { await model.setLocalFolder(folder, url: url) }
            case .failure(let error):
                model.errorMessage = error.localizedDescription
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView().environmentObject(model)
        }
    }

    private var header: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text("同步空间")
                    .font(.system(size: 10, weight: .medium))
                    .tracking(1.6)
                    .foregroundStyle(Theme.faint)
                Text("文件，在设备之间流动")
                    .font(.system(size: 25, weight: .bold))
                    .foregroundStyle(Theme.ink)
            }
            Spacer()
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 17, weight: .regular))
                    .foregroundStyle(Theme.muted)
                    .frame(width: 34, height: 34)
                    .background(Theme.card, in: Circle())
                    .overlay(Circle().stroke(Theme.line, lineWidth: 0.8))
            }
            .buttonStyle(.plain)
        }
    }

    private var status: some View {
        HStack(spacing: 7) {
            StatusDot(color: model.connected ? Theme.ok : Theme.faint)
            Text(model.statusText)
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
                .lineLimit(2)
        }
        .padding(.top, 6)
    }

    private var deviceCard: some View {
        Card {
            HStack(alignment: .top, spacing: 6) {
                deviceColumn(icon: "laptopcomputer",
                             name: model.computerName,
                             sub: macSub,
                             dark: true)
                VStack(spacing: 6) {
                    Rectangle()
                        .fill(model.connected ? Theme.muted.opacity(0.55) : Theme.line)
                        .frame(width: 34, height: 1.5)
                    Text(model.linkLabel)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.faint)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 22)
                deviceColumn(icon: "iphone",
                             name: model.config.deviceName,
                             sub: model.connected ? "已连接" : "已配对 · 离线",
                             dark: false)
            }
        }
    }

    private var macSub: String {
        guard model.connected else { return "未找到设备" }
        if model.remoteActive { return "跨网络 · 已加密" }
        if let host = model.pairing?.host, !host.isEmpty { return host }
        return "同一 Wi-Fi"
    }

    private func deviceColumn(icon: String, name: String, sub: String, dark: Bool) -> some View {
        VStack(spacing: 7) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(dark ? .white : Theme.ink)
                .frame(width: 46, height: 46)
                .background(dark ? Theme.ink : Theme.cardSoft,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            Text(name)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.ink)
                .lineLimit(1)
            Text(sub)
                .font(.system(size: 10))
                .foregroundStyle(Theme.faint)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }

    private var actions: some View {
        VStack(spacing: 10) {
            PrimaryButton(title: model.syncing ? "正在同步…" : "立即同步",
                          enabled: !model.folders.isEmpty && !model.syncing) {
                Task { await model.syncAll(manual: true) }
            }
            SecondaryButton(title: "重新配对") {
                Task { await model.beginRepair() }
            }
        }
    }

    @ViewBuilder
    private var lastSync: some View {
        if let date = model.config.pairs.compactMap(\.lastSync).max() {
            Text("上次同步 \(ago(date))")
                .font(.system(size: 10))
                .foregroundStyle(Theme.faint)
                .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var progress: some View {
        if model.syncing {
            ProgressView(value: Double(min(model.progressDone, model.progressTotal)),
                         total: Double(max(model.progressTotal, 1)))
                .tint(Theme.ink)
        }
    }

    private var foldersHeader: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("电脑上的文件夹")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                Text("\(model.folders.count)")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Theme.cardSoft, in: Capsule())
            }
            Text("每个文件夹对应 iPhone 上的一处存放位置")
                .font(.system(size: 11))
                .foregroundStyle(Theme.faint)
        }
    }

    @ViewBuilder
    private var folderList: some View {
        if model.folders.isEmpty {
            Card {
                VStack(spacing: 5) {
                    Text(model.pairing == nil ? "还没有配对过电脑" : "还没有读取到文件夹")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text("确认电脑上的「内网同步」已打开")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.faint)
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            VStack(spacing: 10) {
                ForEach(model.folders) { folder in
                    folderRow(folder)
                }
            }
        }
    }

    private func folderRow(_ folder: RemoteFolder) -> some View {
        let pair = model.localPair(for: folder)
        return Button {
            pickerFolder = folder
            showPicker = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(Theme.ink)
                    .frame(width: 40, height: 40)
                    .background(Theme.cardSoft, in: RoundedRectangle(cornerRadius: 12,
                                                                    style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(folder.name)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text(pair?.localPath ?? "尚未选择 iPhone 上的存放位置")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.faint)
                        .lineLimit(1)
                    if let result = pair?.lastResult, !result.isEmpty {
                        Text(result)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.faint)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 6) {
                    Text(model.connected ? "已同步" : "待同步")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.muted)
                    Text("更改")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ink)
                }
            }
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Theme.line.opacity(0.7), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var detail: some View {
        if !model.detailText.isEmpty {
            Text(model.detailText)
                .font(.system(size: 11))
                .foregroundStyle(Theme.faint)
                .lineSpacing(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var footer: some View {
        HStack(spacing: 5) {
            Image(systemName: "lock.shield")
                .font(.system(size: 10))
            Text("数据不离开你的设备")
                .font(.system(size: 10))
        }
        .foregroundStyle(Theme.faint)
        .frame(maxWidth: .infinity)
    }

    private func ago(_ date: Date) -> String {
        let seconds = max(0, Date().timeIntervalSince(date))
        if seconds < 60 { return "刚刚" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes) 分钟前" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) 小时前" }
        return "\(hours / 24) 天前"
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var deviceName = ""
    @State private var confirmUnpair = false

    var body: some View {
        NavigationStack {
            Form {
                Section("这台 iPhone") {
                    TextField("设备名称", text: $deviceName)
                        .onSubmit { model.setDeviceName(deviceName) }
                }
                Section("配对") {
                    LabeledContent("电脑", value: model.computerName)
                    LabeledContent("连接方式", value: model.remoteActive ? "跨网络" : "局域网")
                    Button("重新配对") {
                        dismiss()
                        Task { await model.beginRepair() }
                    }
                    Button("断开配对", role: .destructive) {
                        confirmUnpair = true
                    }
                }
                Section("关于") {
                    LabeledContent("客户端", value: "iOS 17+")
                    LabeledContent("传输", value: "局域网直连 · tailcat 跨网")
                    Text("iOS 会在 App 进入后台后暂停同步；回到前台会自动继续。")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.muted)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        model.setDeviceName(deviceName)
                        dismiss()
                    }
                }
            }
            .onAppear { deviceName = model.config.deviceName }
            .confirmationDialog("断开配对会清除电脑和文件夹映射，确定吗？",
                                isPresented: $confirmUnpair, titleVisibility: .visible) {
                Button("断开配对", role: .destructive) {
                    dismiss()
                    Task { await model.unpair() }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }
}
