#!/bin/sh
# 下载 tailcat 的 Android arm64 可执行文件，放进 jniLibs。
# 它会被解压到 nativeLibraryDir 并由 App 以子进程方式执行。
set -eu

VERSION="0.8.0"
SHA256="b89eaad9bf187c1e7b11617c274e7fc7c70050f186ee12f9631e379ceba1bbf1"
HERE="$(cd "$(dirname "$0")" && pwd)"
DEST="$HERE/app/src/main/jniLibs/arm64-v8a"
ASSETS="$HERE/app/src/main/assets"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

URL="https://github.com/tailscale/tailcat/releases/download/v${VERSION}/tailcat_${VERSION}_android_arm64.tar.gz"

echo "下载 tailcat ${VERSION} (android/arm64)…"
curl -fL --retry 3 --connect-timeout 20 -o "$TMP/tailcat.tgz" "$URL"

if command -v shasum >/dev/null 2>&1; then
  CHECK="shasum -a 256"
else
  CHECK="sha256sum"
fi
echo "${SHA256}  $TMP/tailcat.tgz" | $CHECK -c -

tar -xzf "$TMP/tailcat.tgz" -C "$TMP" tailcat LICENSE
mkdir -p "$DEST" "$ASSETS"
install -m 755 "$TMP/tailcat" "$DEST/libtailcat.so"
cp "$TMP/LICENSE" "$ASSETS/tailcat-LICENSE"

echo "✓ $DEST/libtailcat.so"
echo "  现在可以构建 APK：cd android && gradle assembleDebug"
