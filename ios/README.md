# NetSync for iOS

iPhone 端的 NetSync 客户端：扫描 Mac 上的二维码配对，然后在同一 Wi-Fi 下直连；开启「跨网直连」后，也可以通过 tailcat 走加密隧道。

## 需要

- iOS 17+
- Xcode 16+（含 iOS SDK）
- Go 1.24+（构建 tailcat 的 iOS 静态库）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)：`brew install xcodegen`

## 构建

```sh
cd ios
./scripts/setup.sh
open NetSync.xcodeproj
```

脚本会：

1. 拉取 tailcat `v0.8.0` 到 `ios/Vendor/tailcat`（不入库）
2. 用 Go 构建 `CTailcat.xcframework`，包含 macOS、iOS 真机和模拟器
3. 用 `project.yml` 生成 `NetSync.xcodeproj`

首次运行在 Xcode 的 **Signing & Capabilities** 里选择你的开发团队，然后选 iPhone 运行。

## Beta 安装包

[Releases](https://github.com/lvhao/net-sync/releases/tag/ios-v0.1.0-beta.1) 里有 `0.1.0-beta.1` 的未签名 IPA。

未签名 IPA 不能直接安装，需要用自己的 Apple ID 重签：

- 用 AltStore / Sideloadly 等工具自签安装（免费 Apple ID 有效期 7 天）
- 或者直接用 Xcode 打开本工程，选择自己的 Team 运行到手机

## 使用

1. Mac 上打开 NetSync，手机与 Mac 在同一 Wi-Fi。
2. iPhone 打开 NetSync，用相机扫 Mac 左侧的二维码。
3. 在「电脑上的文件夹」里点每个文件夹，选择 iPhone 上的存放位置（默认是 App 的 Documents/<文件夹名>，可在「文件」App 里看到）。
4. 回到 App 前台会自动同步；也可以下拉刷新或点「立即同步」。

### 跨网

1. Mac 上打开「跨网直连」开关，等状态变成「已就绪」。
2. iPhone 点「重新配对」，重新扫同一个二维码（此时二维码已带上 `tc` 隧道地址）。
3. 之后 App 会先试局域网，1.5 秒不通再走 tailcat；回到同一 Wi-Fi 自动切回直连。

### 模拟器没有相机

可以用「粘贴配对链接」：把 Mac 上二维码对应的 `http://…/pair?…` 链接粘贴进去即可。也可以在 Mac 上执行：

```sh
xcrun simctl openurl booted "netsync://pair?data=<percent-encoded JSON>"
```

## 已知限制

- iOS 会在 App 进入后台后暂停执行，所以同步只在前台进行；回到前台会自动继续。
- 跨网依赖 tailcat，只有 iOS 17+ 且链接了 TailcatKit 的构建才可用；没有链接时局域网仍然可用。
- 局域网传输是明文 HTTP，安全性依赖你对 Wi-Fi 的信任；跨网走 WireGuard 加密。
- 文件夹访问通过系统文件选择器授权，书签保存在本机；删除 App 会一并清除。

## 结构

- `NetSync/Model` — 配对解析、配置、同步基线
- `NetSync/Net` — 局域网 URLSession、TailcatKit 隧道、自动选路
- `NetSync/Sync` — 与 Android 相同的「基线 + 三方比对」同步
- `NetSync/UI` — SwiftUI 界面与 AVFoundation 扫码
- `scripts/setup.sh` — 依赖与 Xcode 工程生成
