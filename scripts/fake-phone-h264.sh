#!/bin/bash
# 模拟一台 iPhone 用 H.264 推流，用来在没有真机时验证 Mac 端整条链路
#
# 用法：./scripts/fake-phone-h264.sh [主机] [端口] [宽] [高] [帧率] [秒数] [码率] [保持秒数] [方向] [起始帧模式] [P帧保持秒数]
#
# 「保持秒数」> 0：推完流后保持连接但不再发帧（模拟手机锁屏后的中间态）
# 「方向」：0 / 90 / 180 / 270，验证电脑端会不会跟着画面方向转
# 「起始帧模式」= 1：第一帧发 P 帧而不是关键帧，模拟「电脑端刚连上、解码器没有参考帧」
#                     （修复前会闪绿屏，修复后应当显示「等待画面」，等关键帧到了才出画）
# 「P帧保持秒数」：先发 P 帧之后停多久才发关键帧，用来在那个状态下截图
set -e
cd "$(dirname "$0")/.."

HOST=${1:-127.0.0.1}
PORT=${2:-8790}
WIDTH=${3:-720}
HEIGHT=${4:-1556}
FPS=${5:-15}
SECONDS=${6:-10}
BITRATE=${7:-2000000}
HOLD=${8:-0}
ORIENTATION=${9:-0}
START_WITH_P_FRAME=${10:-0}
P_FRAME_HOLD=${11:-3}
# 音频模式：0 = 不发，1 = 连续，2 = 稀疏（段与段之间有空档）
AUDIO_MODE=${12:-0}
BIN=/tmp/fakeh264

swiftc -O -o "$BIN" \
  Shared/WireProtocol.swift \
  Shared/Audio/AudioFormat.swift \
  tools/TestH264Encoder.swift \
  tools/FakePhoneH264.swift

"$BIN" "$HOST" "$PORT" "$WIDTH" "$HEIGHT" "$FPS" "$SECONDS" "$BITRATE" "$HOLD" "$ORIENTATION" "$START_WITH_P_FRAME" "$P_FRAME_HOLD" "$AUDIO_MODE"
