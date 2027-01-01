#!/bin/bash
# H.264 编解码往返自测：不需要 iPhone，在本机验证 Mac 端解码链路
set -e
cd "$(dirname "$0")/.."

OUT=${1:-/tmp}
BIN=/tmp/h264roundtrip

swiftc -O -o "$BIN" \
  Shared/WireProtocol.swift \
  MacReceiver/Server/H264Decoder.swift \
  tools/TestH264Encoder.swift \
  tools/H264RoundTrip.swift

"$BIN" "$OUT"
