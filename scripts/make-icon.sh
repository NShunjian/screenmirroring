#!/bin/bash
# 重新生成 App 图标（矢量绘制，无需 AI 出图）
#   - iOS：满幅方图，单尺寸 1024，不透明
#   - macOS：Big Sur 风格 squircle + 投影，输出 16~1024 各槽位
set -euo pipefail
cd "$(dirname "$0")/.."

echo "▶ 生成图标 …"
swift tools/MakeIcon.swift

echo "▶ 图标已写入资源目录，重新编译才会生效："
echo "  ./scripts/build-and-run-mac.sh          # Mac 端"
echo "  Xcode 里直接 ⌘R 即可                    # iPhone 端"
