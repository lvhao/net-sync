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
fi

# 有 Android 产物就一并塞进 App，手机扫码即可下载安装
if [ -f out/netsync.apk ]; then
  cp out/netsync.apk "$APP/Contents/Resources/out/netsync.apk"
fi

swiftc -O -o "$APP/Contents/MacOS/NetSync" \
  macapp/main.swift macapp/app.swift macapp/server.swift \
  macapp/tailcat.swift macapp/remote.swift

# 嵌套的可执行文件必须先单独签名，再签整个 App
if [ -f "$APP/Contents/Resources/bin/tailcat" ]; then
  codesign --force --sign - "$APP/Contents/Resources/bin/tailcat"
fi
codesign --force --sign - "$APP"
echo "已生成 $APP"
