#!/bin/bash
# 编译 Mac 端接收器并启动
#   - 产物输出到工程目录的 build/ScreenMirrorReceiver.app（可直接双击）
#   - 也可以用 Xcode 打开 ScreenMirroring.xcodeproj 运行 MacReceiver scheme
set -euo pipefail
cd "$(dirname "$0")/.."

BUILD_ROOT="${TMPDIR:-/tmp}/screenmirror-build"
APP="build/ScreenMirrorReceiver.app"

echo "▶ 编译 Release 版 …"
xcodebuild -project ScreenMirroring.xcodeproj -scheme MacReceiver \
  -configuration Release \
  -derivedDataPath "$BUILD_ROOT" \
  CODE_SIGN_IDENTITY="-" CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=NO \
  build | tail -3

mkdir -p build
rm -rf "$APP"
cp -R "$BUILD_ROOT/Build/Products/Release/ScreenMirrorReceiver.app" "$APP"
codesign -s - --force --deep "$APP" 2>/dev/null || true

echo "▶ 启动 $APP"
open "$APP"
echo "✓ 已启动。窗口标题是「投屏接收器」，保持窗口打开即可接收手机画面。"
echo "  产物路径：$(cd "$(dirname "$APP")" && pwd)/$(basename "$APP")"
