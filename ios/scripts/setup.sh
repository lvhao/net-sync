#!/bin/sh
# 准备 iOS 工程：取 tailcat v0.8.0，构建 TailcatKit 的 XCFramework，再生成 Xcode 工程。
# 需要 Xcode（含 iOS SDK）、Go 和 XcodeGen。
set -eu

cd "$(dirname "$0")/.."
ROOT=$(pwd)

if ! xcodebuild -version >/dev/null 2>&1; then
  echo "需要先安装 Xcode，并在 Xcode → Settings → Locations 里选中它。" >&2
  exit 1
fi
if ! command -v go >/dev/null 2>&1; then
  echo "需要 Go 1.24+（tailcat 的构建依赖）。" >&2
  exit 1
fi
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "需要 XcodeGen：brew install xcodegen" >&2
  exit 1
fi

if [ ! -d Vendor/tailcat ]; then
  echo "==> 获取 tailcat v0.8.0"
  mkdir -p Vendor
  git clone --depth 1 --branch v0.8.0 https://github.com/tailscale/tailcat.git Vendor/tailcat
fi

echo "==> 构建 CTailcat.xcframework（macOS / iOS / 模拟器）"
make -C Vendor/tailcat/swift xcframework

echo "==> 生成 NetSync.xcodeproj"
xcodegen generate

echo
echo "完成：open NetSync.xcodeproj"
echo "首次运行请在 Signing & Capabilities 里选择你的开发团队。"
