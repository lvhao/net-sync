#!/bin/sh
# 构建 macOS 端的 tailcat 命令行（arm64 + x86_64 通用二进制），放进 out/tailcat。
# build-mac.sh 会优先使用它，这样 Intel 机器上的「跨网直连」也能用。
#
# 需要 Go 1.24+。不需要 Xcode：这里用 CGO_ENABLED=0 交叉编译，
# 与 tailcat 官方 Homebrew 包的功能一致（WireGuard 走纯 Go 实现）。
set -eu

VERSION="${TAILCAT_VERSION:-0.8.0}"
HERE="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if ! command -v go >/dev/null 2>&1; then
  echo "需要 Go 1.24+ 才能构建 tailcat。" >&2
  exit 1
fi

echo "==> 获取 tailcat v${VERSION}"
git clone --depth 1 --branch "v${VERSION}" \
  https://github.com/tailscale/tailcat.git "$WORK/tailcat"

echo "==> 交叉编译 arm64 / x86_64"
for arch in arm64 amd64; do
  ( cd "$WORK/tailcat" && \
    CGO_ENABLED=0 GOOS=darwin GOARCH="$arch" \
    go build -trimpath -ldflags "-s -w -X main.version=v${VERSION}" \
      -o "$WORK/tailcat_$arch" ./cmd/tailcat )
done

mkdir -p "$HERE/out"
rm -f "$HERE/out/tailcat"
lipo -create -output "$HERE/out/tailcat" "$WORK/tailcat_arm64" "$WORK/tailcat_amd64"
chmod 755 "$HERE/out/tailcat"
cp "$WORK/tailcat/LICENSE" "$HERE/licenses/tailcat-LICENSE" 2>/dev/null || true

echo "✓ $HERE/out/tailcat ($(lipo -archs "$HERE/out/tailcat"))"
