<p align="center">
  <img src="macapp/icon/netsync-1024.png" width="120" alt="NetSync">
</p>

<h1 align="center">NetSync · 内网同步</h1>

<p align="center">
  Mac ↔ Android / iOS 在同一个 Wi-Fi 下直接互传文件 —— 不经过云服务，不需要账号，不装服务器。<br>
  不在同一个网络时，可以开启可选的跨网络加密隧道（实验性）。
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: MIT" src="https://img.shields.io/badge/license-MIT-blue.svg"></a>
  <img alt="macOS 12+" src="https://img.shields.io/badge/macOS-12%2B-black">
  <img alt="Android 8.0+" src="https://img.shields.io/badge/Android-8.0%2B-3ddc84">
  <img alt="iOS 17+" src="https://img.shields.io/badge/iOS-17%2B-000000">
  <img alt="跨网络：实验性" src="https://img.shields.io/badge/%E8%B7%A8%E7%BD%91%E7%BB%9C-%E5%AE%9E%E9%AA%8C%E6%80%A7-C77700">
</p>

Local-first file sync between macOS and Android / iOS over your LAN, with an
optional WireGuard-based tunnel for when the two devices aren't on the same network.

---

## 为什么

手机和电脑明明在同一个 Wi-Fi 下，传文件却还要经过别人的服务器：网盘限速、微信压图、iCloud 只能同步它自己管的目录。

NetSync 默认只做一件事：**在你自己的局域网里，把两个文件夹同步成一样**。数据不离开你的网络；需要时再手动开一条端到端加密的跨网络隧道。

## 特性

- **局域网直连**：Mac 端内嵌 HTTP 服务，手机直连电脑，不经过任何第三方
- **跨网络（实验性）**：手机不在同一 Wi-Fi 时，通过 [tailcat](https://github.com/tailscale/tailcat) 的 WireGuard 数据平面连接；能打洞就直连，打不通自动经 DERP 中继
- **一个二维码**：同时承担「下载 App」和「配对」；打开「跨网直连」开关后，同一个二维码会自动带上隧道地址
- **自动选路**：手机先试局域网直连，不通再自动走加密隧道，回到同一 Wi-Fi 又自动切回直连
- **自动同步**：回到前台立即同步；Android 之后每 60 秒一次，iOS 也可以下拉刷新或点「立即同步」
- **双向同步**：新增 / 修改 / 删除都会同步；两边同时修改时保留较新的一份，另一份存为冲突副本
- **多文件夹**：Mac 端可添加任意多个目录，手机上为每个目录选择本地位置
- **设备管理**：同步拓扑图实时显示在线 / 离线，可单独暂停某台手机的同步
- **零外部依赖**：Mac 端是原生 App，不需要 Docker、数据库或常驻终端；跨网络组件已内置在 App / APK 里

## 截图

| Mac 端 | Android 端 |
|---|---|
| <img src="docs/screenshots/mac.png" width="720" alt="Mac 端：二维码配对与同步拓扑"> | <img src="docs/screenshots/android.png" width="260" alt="Android 端：设备连接与文件夹同步"> |

## 工作方式

```text
┌────────────────┐       HTTP :8765         ┌──────────────────────────┐
│ Android / iOS  │  ⇄  X-Sync-Token 鉴权  ⇄  │ macOS App（内嵌服务）     │
│ App            │                            │ Swift / AppKit           │
└────────────────┘                            │  └─ 直接读写本地文件夹    │
                                              └──────────────────────────┘
```

- Mac 端启动后监听 `8765`，生成随机配对令牌；手机扫码拿到 `host + port + token`
- 之后的每个请求都带 `X-Sync-Token`，服务只接受已配对的设备
- 手机按「大小 + 修改时间」判断文件是否变化，只传有变化的文件
- 服务状态保存在 `~/Library/Application Support/NetSync/`

跨网络时，同一套 HTTP 协议跑在 tailcat 隧道里：

```text
┌──────────────┐   HTTP :随机端口   ┌───────────────┐   WireGuard    ┌───────────────┐
│ Android App  │  ⇄              ⇄  │ tailcat 客户端 │  ⇄ 直连/DERP ⇄ │ tailcat 服务端 │
└──────────────┘                    └───────────────┘                └───────┬───────┘
                                                                           │ HTTP :8765
                                                                    ┌──────▼───────┐
                                                                    │ macOS App    │
                                                                    └──────────────┘
```

- Mac 端打开「跨网直连」开关后生成一个固定的 `tc...` 设备地址（内含 WireGuard 预共享密钥）
- 手机端保存地址和配对令牌，在 App 内起一条到 Mac 同步端口的隧道（Android 用 `tailcat forward` 子进程，iOS 用 TailcatKit 进程内连接）
- 隧道优先尝试 UDP 打洞直连；打不通时经 Tailscale 的公共 DERP 中继（限速、节点在海外）
- 不需要 Tailscale 账号，也不修改系统路由或 DNS

## 快速开始

不想自己编译的话，直接下载 [Releases](https://github.com/lvhao/net-sync/releases) 里的三个包：

| 平台 | 文件 | 说明 |
|---|---|---|
| macOS 12+ | `NetSync-<版本>-macos-universal.zip` | 通用二进制（Apple Silicon + Intel），未公证 |
| Android 8.0+ | `NetSync-<版本>-android.apk` | debug 签名，可直接安装 |
| iOS 17+ | `NetSync-<版本>-ios-unsigned.ipa` | 未签名，需要自签 |

macOS 端未签名、未公证，首次打开会被 Gatekeeper 拦住：右键 App →「打开」，
或者执行 `xattr -dr com.apple.quarantine /Applications/NetSync.app`。

iOS 的未签名 IPA 不能直接安装，用 AltStore / Sideloadly 自签（免费 Apple ID 有效期 7 天），
或者拉源码用 Xcode 选自己的 Team 运行。

下面是从源码构建各端的方法。

### 1. 构建 Mac 端

需要 macOS 12+ 和 Xcode Command Line Tools（`xcode-select --install`）。

```bash
git clone https://github.com/lvhao/net-sync.git
cd net-sync
./build-mac.sh
open NetSync.app
```

首次打开会请求文件夹访问权限，选择要同步的目录并允许。

跨网络功能需要构建时能找到 tailcat（0.8.0+）：

```bash
brew install tailcat
./build-mac.sh
```

没有安装也能构建，只是「跨网直连」不可用。构建脚本按 `NETSYNC_TAILCAT` →
`out/tailcat` → PATH → Homebrew 的顺序查找，并把二进制签名后放进 App。

要发布时，用下面的命令编出 arm64 + x86_64 通用二进制，再编出通用 App：

```bash
./scripts/fetch-tailcat-macos.sh              # 需要 Go，交叉编译出 out/tailcat
NETSYNC_ARCHS="arm64 x86_64" ./build-mac.sh   # 通用 App
```

`NETSYNC_MIN_MACOS` 可以覆盖最低系统版本，默认 12.0，和 `Info.plist` 保持一致。

也可以双击 `启动同步.command`，直接用命令行版服务。

### 2. 构建 Android 端

需要 JDK 17、Android SDK 34 和 Gradle。跨网络组件需要先下载：

```bash
./android/fetch-tailcat.sh
cd android
gradle assembleDebug
```

脚本会从 tailcat v0.8.0 的 GitHub Release 下载 Android arm64 组件并校验 SHA256。
不执行也能构建，但 APK 不含跨网络组件（手机端会提示不支持）；带组件的 APK 大约多 8 MB，
且跨网络仅 arm64 手机可用。

产物在 `android/app/build/outputs/apk/debug/app-debug.apk`。

如果想让 Mac 端的「下载 Android App」按钮可用，把 APK 放到 `out/netsync.apk`：

```bash
mkdir -p out
cp android/app/build/outputs/apk/debug/app-debug.apk out/netsync.apk
./build-mac.sh   # 重新构建，把 APK 打进 App
```

> `android/local.properties` 是本机 SDK 路径，已被 gitignore；Android Studio 会自动生成。

### 3. 构建 iOS 端

需要 Xcode 16+、Go 和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。iOS 端的跨网络组件通过
TailcatKit 在进程内运行，构建前要先编译它的静态库：

```bash
brew install go xcodegen
cd ios
./scripts/setup.sh      # 拉取 tailcat v0.8.0、编译 CTailcat.xcframework、生成 Xcode 工程
open NetSync.xcodeproj
```

在 Xcode 里选一个 iPhone 运行即可（真机需要选自己的开发者账号签名）。iOS 端要求 iOS 17+；
模拟器没有相机，可以用「粘贴配对链接」完成配对。

也可以直接下载 [Releases](https://github.com/lvhao/net-sync/releases) 里的未签名 beta IPA，
用 AltStore / Sideloadly 自签安装。未签名包不能直接安装，免费 Apple ID 签名的有效期是 7 天。

> iOS 端是首版：同步只在 App 前台进行，不做后台常驻。

### 4. 配对

1. Mac 上打开 NetSync，窗口左侧出现二维码
2. 手机安装 App（Android 可扫同一个二维码下载 APK；iOS 用 Release 里的 IPA 或 Xcode 构建安装）
3. 手机点「扫码添加电脑」，扫 Mac 窗口里的二维码
4. 给每个文件夹选择手机上的目标目录

完成。之后手机回到前台会自动同步。

### 5. 跨网直连（可选）

手机不在同一个 Wi-Fi 时：

1. Mac 左侧面板打开「跨网直连」开关
2. 等开关旁的状态变成「已就绪」——二维码会自动换成含隧道地址的新码，不需要复制任何东西
3. 手机点「重新配对」，扫这个新二维码
4. 手机显示「跨网络 · 已加密」后，同步行为和局域网一样

二维码里同时带局域网地址和隧道地址。App 每次请求先试局域网，1.5 秒不通就自动走隧道；回到同一 Wi-Fi 又会切回直连，不需要手动切换。
二维码本身始终是 `http://…/pair` 链接；用系统相机（而不是 App 内扫码）扫，仍然进入原来的安装 / 配对落地页。
跨网直连可以随时关掉开关，之后二维码会自动恢复成只含局域网地址。

设备地址首次生成后保持不变，App 重启也不用重新配对。二维码包含配对令牌和隧道密钥，等同于密码，请只给自己的手机扫。
想换一个地址：退出 App，删除 `~/Library/Application Support/NetSync/tailcat/netsync.private.json`，再重新开启。

## 使用

### Mac 端

- 双击 `NetSync.app` 即可，不需要开终端
- 左侧是使用说明：**一个二维码**同时承担安装与配对（已装 App 会直接打开配对，没装则先下载）
- 左侧「跨网直连」开关：打开后建立隧道，二维码自动带上隧道地址；开关旁显示建立中、已就绪或失败原因
- 右侧是一张同步拓扑图，也是唯一的操作区：
  - 左卡片 = 这台电脑 + 文件夹清单（名称下显示完整路径）
  - 卡片底部「＋ 添加文件夹」是新增目录的唯一入口
  - 悬停文件夹行，右侧出现「×」可移除该目录（只解除同步，不删文件）
  - 连线：**实线 = 已连接，虚线 + 红色 × = 已断开 / 离线**
  - 90 秒收不到手机心跳即显示离线；离线超过 2.5 分钟自动从拓扑移除，
    同一台手机重新配对产生的新设备 ID 也会顶掉同名的旧节点
  - 点连线可暂停或恢复这台手机的同步
- 关掉窗口后服务继续在菜单栏运行，点菜单栏图标可重新打开窗口

### 同步规则

- 只传有变化的文件（按大小 + 修改时间判断）
- 一侧新增 → 复制到另一侧
- 一侧修改 → 推到另一侧
- 一侧删除 → 另一侧同步删除
- 两边同时改 → 保留较新的一侧，另一份存为 `*.conflict-时间戳`

### 不同步的内容

| 排除项 | 原因 |
|---|---|
| `.git` `.smart-env` `.obsidian` | 体积大、各设备各建各的 |
| `copilot` `videos` | 缓存与大素材，手机不需要 |
| `*.db` `*.sqlite` 等数据库文件 | 运行中的数据库不适合边改边传 |
| `*.conflict-*` `*.part` | 冲突副本与临时文件 |

命令行版还支持在目录里放 `.netsyncignore`，一行一条规则。

## 命令行版（开发调试）

`mac_server.py` 是同一套协议的命令行实现，方便在终端里调试：

```bash
python3 -m pip install -r requirements.txt    # 生成配对二维码需要 qrcode
NETSYNC_FOLDER=~/notes ./run-server.sh        # 指定同步目录（默认当前目录）
./run-server.sh --port 8765                   # 换端口
./run-server.sh --print-pairing               # 打印配对地址和二维码
./start-bg.sh                                 # 后台启动
```

- 解释器可用 `NETSYNC_PYTHON` 指定（项目内的 `.env.local` 会被自动读取）
- 日志：`~/Library/Application Support/NetSync/server.log`

## 安全

- 局域网模式只监听本机端口，不经过任何第三方服务器
- 跨网络模式使用 WireGuard 端到端加密；DERP 中继只转发加密后的数据，看不到文件内容，但能看到连接元数据（IP、时间、流量大小）
- 所有文件请求都要带配对令牌（`X-Sync-Token`）
- `/pair` 和 `/api/pair` 只在局域网可达；即使有人拿到 `tc...` 地址，也不能通过隧道换取令牌
- 令牌首次启动随机生成，只保存在本机；跨网络的 `tc...` 地址本身也是凭据，请和二维码一起保密
- **注意**：局域网传输仍是明文 HTTP，安全性依赖你对局域网环境的信任

## 项目结构

```text
net-sync/
├── macapp/                 # macOS App（Swift / AppKit）
│   ├── main.swift
│   ├── app.swift           # 窗口、二维码、同步拓扑图
│   ├── server.swift        # 内嵌 HTTP 同步服务
│   ├── tailcat.swift       # 跨网络隧道（tailcat 子进程管理）
│   ├── Info.plist
│   └── icon/               # App 图标源文件
├── android/                # Android 客户端（Java + ZXing 扫码）
│   ├── app/src/main/java/com/lvhao/netsync/
│   └── fetch-tailcat.sh    # 下载并校验 tailcat Android 组件
├── ios/                    # iOS 客户端（SwiftUI + TailcatKit）
│   ├── NetSync/            # App 源码
│   ├── Vendor/tailcat/     # setup.sh 拉取的 tailcat（gitignore）
│   └── scripts/setup.sh    # 编译 XCFramework 并生成 Xcode 工程
├── licenses/               # 第三方许可证
├── scripts/
│   └── fetch-tailcat-macos.sh  # 交叉编译 macOS 通用 tailcat
├── .github/workflows/
│   └── release.yml         # 三端打包，推 v* 标签时发 Release
├── mac_server.py           # 命令行版服务
├── mac_gui.py              # 旧版 Python GUI（保留参考）
├── build-mac.sh            # 构建 NetSync.app
├── run-server.sh           # 前台运行命令行版
├── start-bg.sh             # 后台运行命令行版
├── requirements.txt
└── out/                    # Android 产物（gitignore）
```

## 已知限制

- 默认局域网直连；跨网络是实验性功能，依赖 Tailscale 的公共 DERP 中继，速度取决于网络，Android 端仅 arm64 可用
- 跨网络需要 Mac 构建时内置 tailcat；Android APK 需要执行过 `./android/fetch-tailcat.sh`，iOS 需要先运行 `ios/scripts/setup.sh`
- 手机端是轮询同步（前台每 60 秒），不是实时监听；iOS 端首版只在前台同步
- 按整文件传输，没有块级增量
- 数据库文件（`*.db` / `*.sqlite`）默认跳过，避免同步到写入中的状态
- iOS beta 以未签名 IPA 发布，需要自签安装；正式 TestFlight 分发需要 Apple Developer 账号
- macOS 包是 ad-hoc 签名、未公证的，首次打开需要右键「打开」或手动去掉 quarantine 属性
- Android 包是 debug 签名的，不是 Play 商店版本
- 没有 Windows 客户端
- 个人项目，接口和界面都可能变

## License

[MIT](LICENSE) © 2026 lvhao

## 致谢

- [tailcat](https://github.com/tailscale/tailcat)（BSD-3-Clause）—— 跨网络传输，Tailscale 数据平面
- [ZXing](https://github.com/zxing/zxing)（Apache-2.0）—— Android 端扫码
- [AndroidX CameraX](https://developer.android.com/jetpack/androidx/releases/camera) —— 相机预览
- [qrcode](https://github.com/lincolnloop/python-qrcode) —— 命令行版配对二维码
