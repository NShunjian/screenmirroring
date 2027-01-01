#!/bin/bash
# 把 iPhone 端编译成 .app 并安装到已连接的 iPhone
#
# 前置条件（只需做一次）：
#   用 Xcode 打开 ScreenMirroring.xcodeproj → 选中 iPhoneMirror target →
#   Signing & Capabilities → 勾选 Automatically manage signing → Team 选你的 Apple ID → 编译一次
#   之后 Xcode 会把签名信息写进工程，可用下面的命令查看：
#     xcodebuild -project ScreenMirroring.xcodeproj -target iPhoneMirror -showBuildSettings | grep DEVELOPMENT_TEAM
#
# 用法：
#   ./scripts/install-iphone.sh [TEAM_ID]
set -euo pipefail
cd "$(dirname "$0")/.."

TEAM_ID="${1:-$(xcodebuild -project ScreenMirroring.xcodeproj -target iPhoneMirror -showBuildSettings 2>/dev/null | awk -F' = ' '/DEVELOPMENT_TEAM/ {print $2; exit}')}"

if [ -z "$TEAM_ID" ]; then
  echo "✗ 找不到签名 Team。请先在 Xcode 里完成一次签名，或用参数传入 TEAM_ID。"
  exit 1
fi

echo "▶ 使用 Team $TEAM_ID 编译到真机 …"
xcodebuild -project ScreenMirroring.xcodeproj -scheme iPhoneMirror \
  -configuration Debug \
  -destination 'generic/platform=iOS' \
  DEVELOPMENT_TEAM="$TEAM_ID" \
  -allowProvisioningUpdates \
  build

APP=$(find "${HOME}/Library/Developer/Xcode/DerivedData/ScreenMirroring-"*/Build/Products/Debug-iphoneos \
  -maxdepth 1 -name "ScreenMirror.app" | head -1)

if [ -z "$APP" ]; then
  echo "✗ 没找到 iPhone 产物"
  exit 1
fi

echo "▶ 安装到 iPhone …"
xcrun devicectl device install app --device "$DEVICE_UDID" "$APP" 2>/dev/null \
  || xcrun devicectl device install app "$APP"

echo "✓ 安装完成，打开 iPhone 上的「投屏」App 即可。"
