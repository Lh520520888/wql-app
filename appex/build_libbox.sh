#!/usr/bin/env bash
# 编译 Libbox.xcframework（sing-box 的 Go 内核 + gomobile 绑定）
# 产物：Frameworks/Libbox.xcframework + 头文件 Libbox.objc.h
set -euo pipefail

cd "$(dirname "$0")/.."

SING_BOX_TAG="${SING_BOX_TAG:-v1.11.15}"
WORK=".build/sing-box"

command -v go >/dev/null || { echo "缺 Go"; exit 1; }
go version

if [ ! -d "$WORK" ]; then
  echo "==> 拉 sing-box $SING_BOX_TAG"
  mkdir -p .build
  git clone --depth 1 --branch "$SING_BOX_TAG" https://github.com/SagerNet/sing-box "$WORK"
fi

export PATH="$PATH:$(go env GOPATH)/bin"
go install golang.org/x/mobile/cmd/gomobile@latest >/dev/null 2>&1 || true
gomobile init >/dev/null 2>&1 || true

ROOT="$(pwd)"
cd "$WORK"
echo "==> 编译 apple 目标（gvisor 很吃 CPU，3-10 分钟）"
go run ./cmd/internal/build_libbox -target apple

FW="$(find . -maxdepth 4 -name 'Libbox.xcframework' -type d | head -1)"
[ -n "$FW" ] || { echo "没找到 Libbox.xcframework"; go run ./cmd/internal/build_libbox -h || true; exit 1; }
echo "framework: $FW"

cd "$ROOT"
rm -rf Frameworks/Libbox.xcframework
mkdir -p Frameworks
cp -R "$WORK/${FW#./}" Frameworks/

echo "==> 头文件"
find "$WORK" -name 'Libbox*.h' -not -path '*/.git/*' | head -20 | tee /tmp/libbox_headers.txt
du -sh Frameworks/Libbox.xcframework