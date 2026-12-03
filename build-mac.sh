#!/bin/zsh
# 构建 NetSync.app（原生 AppKit，内嵌同步服务）
set -euo pipefail
cd "$(dirname "$0")"

APP="NetSync.app"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/out" "$APP/Contents/Resources/bin"

cp macapp/Info.plist "$APP/Contents/Info.plist"
cp macapp/icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cp mac_server.py "$APP/Contents/Resources/mac_server.py"

# 跨网络传输组件（可选）：优先用 out/tailcat，其次是已安装的 tailcat。
# 没有也能构建，只是「跨网络访问」不可用。
TAILCAT=""
for candidate in "${NETSYNC_TAILCAT:-}" "out/tailcat" "$(command -v tailcat 2>/dev/null)" \
                 "/opt/homebrew/bin/tailcat" "/usr/local/bin/tailcat"; do
  if [ -n "$candidate" ] && [ -x "$candidate" ]; then
    TAILCAT="$candidate"
    break
  fi
done

if [ -n "$TAILCAT" ]; then
  cp "$TAILCAT" "$APP/Contents/Resources/bin/tailcat"
  chmod +x "$APP/Contents/Resources/bin/tailcat"
  if [ -f licenses/tailcat-LICENSE ]; then
    cp licenses/tailcat-LICENSE "$APP/Contents/Resources/tailcat-LICENSE"
  fi
  echo "已内置 tailcat: $("$TAILCAT" --version 2>/dev/null || echo unknown)"
else
  echo "提示：未找到 tailcat，跨网络功能不可用。"
  echo "      安装后重新构建即可：brew install tailcat && ./build-mac.sh"
  echo "      或者自己编一个通用二进制：./scripts/fetch-tailcat-macos.sh"
fi

# 有 Android 产物就一并塞进 App，手机扫码即可下载安装
if [ -f out/netsync.apk ]; then
  cp out/netsync.apk "$APP/Contents/Resources/out/netsync.apk"
fi

# 目标架构：默认只编当前机器，发布时传 NETSYNC_ARCHS="arm64 x86_64" 出通用包。
# 最低系统版本跟 Info.plist 的 LSMinimumSystemVersion 保持一致。
ARCHS="${NETSYNC_ARCHS:-$(uname -m)}"
MIN_MACOS="${NETSYNC_MIN_MACOS:-12.0}"

mkdir -p "$APP/Contents/MacOS"
TMPDIR_BUILD=$(mktemp -d)
trap 'rm -rf "$TMPDIR_BUILD"' EXIT
ARCH_COUNT=0
for arch in ${=ARCHS}; do
  swiftc -O -target "${arch}-apple-macos${MIN_MACOS}" -o "$TMPDIR_BUILD/NetSync.$arch" \
    macapp/main.swift macapp/app.swift macapp/server.swift macapp/tailcat.swift
  ARCH_COUNT=$((ARCH_COUNT + 1))
done

if [ "$ARCH_COUNT" -eq 1 ]; then
  cp "$TMPDIR_BUILD"/NetSync.* "$APP/Contents/MacOS/NetSync"
else
  lipo -create -output "$APP/Contents/MacOS/NetSync" "$TMPDIR_BUILD"/NetSync.*
fi

# 嵌套的可执行文件必须先单独签名，再签整个 App
if [ -f "$APP/Contents/Resources/bin/tailcat" ]; then
  codesign --force --sign - "$APP/Contents/Resources/bin/tailcat"
fi
codesign --force --sign - "$APP"
echo "已生成 $APP ($(lipo -archs "$APP/Contents/MacOS/NetSync" 2>/dev/null || echo unknown))"
