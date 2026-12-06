#!/bin/bash
# 编译北极星隧道扩展（单个 appex，不经过 Theos，避免 Theos bundle.mk 版本差异）
# 用法: build_appex.sh <输出目录 .appex 路径>
set -euo pipefail

OUT="$1"
SRC_DIR="$(cd "$(dirname "$0")/../PolarisTunnel" && pwd)"

if [ -z "${OUT}" ]; then
  echo "usage: $0 <out.appex>" >&2
  exit 1
fi

SDK="$(xcrun --sdk iphoneos --show-sdk-path)"
CLANG="$(xcrun --sdk iphoneos -f clang)"

rm -rf "$OUT"
mkdir -p "$OUT"

echo "==> 编译隧道扩展 (SDK: $SDK)"
"$CLANG" \
  -arch arm64 \
  -isysroot "$SDK" \
  -miphoneos-version-min=15.0 \
  -fobjc-arc -O2 \
  -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
  -framework Foundation \
  -framework NetworkExtension \
  -framework Security \
  -e _NSExtensionMain \
  -o "$OUT/PolarisTunnel" \
  "$SRC_DIR/PolarisTunnelProvider.m"

cp "$SRC_DIR/Info.plist" "$OUT/Info.plist"

# CI 阶段先用扩展自己的 entitlements 占位签名；服务器会用 tunnel.mobileprovision 重签
LDID="${THEOS:-/opt/theos}/bin/ldid"
if [ -x "$LDID" ]; then
  "$LDID" -S"$SRC_DIR/tunnel.entitlements" "$OUT/PolarisTunnel"
elif command -v ldid >/dev/null 2>&1; then
  ldid -S"$SRC_DIR/tunnel.entitlements" "$OUT/PolarisTunnel"
else
  echo "!! 未找到 ldid，扩展暂未签名（服务器端 zsign 会补签）"
fi

echo "==> 扩展产物: $OUT ($(ls -l "$OUT/PolarisTunnel" | awk '{print $5}') B)"