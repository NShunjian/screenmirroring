#!/bin/bash
# 编译并运行「假手机」，在没有 iPhone 时也能预览 Mac 端画面
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="${TMPDIR:-/tmp}/fakephone"
HOST="${1:-127.0.0.1}"
PORT="${2:-8790}"

echo "▶ 编译 FakePhone …"
swiftc -O -o "$OUT" Shared/WireProtocol.swift tools/FakePhone.swift

echo "▶ 连接 $HOST:$PORT …"
exec "$OUT" "$HOST" "$PORT"
