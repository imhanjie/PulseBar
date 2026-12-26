#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
mode="${1:-run}"
case "$mode" in
  run|--verify|--verify-panel|--debug|--logs|--telemetry) ;;
  *) echo "用法: $0 [run|--verify|--verify-panel|--debug|--logs|--telemetry]" >&2; exit 2 ;;
esac

derived="$PWD/.build/DerivedData"
app="$derived/Build/Products/Debug/PulseBar.app"
binary="$app/Contents/MacOS/PulseBar"

# 只停止从当前工程启动的实例和它的播放监听进程。
while read -r pid; do
  if [[ "$(ps -p "$pid" -o comm=)" == "$binary" ]]; then
    pkill -P "$pid" -x perl || true
    kill "$pid" || true
    for ((attempt = 0; attempt < 60; attempt++)); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.05
    done
    if kill -0 "$pid" 2>/dev/null; then
      echo "旧的 PulseBar 尚未退出，已取消重复启动。" >&2
      exit 1
    fi
  fi
done < <(pgrep -x PulseBar || true)

xcodebuild -quiet -project PulseBar.xcodeproj -scheme PulseBar -configuration Debug \
  -destination "platform=macOS,arch=$(uname -m)" -derivedDataPath "$derived" build
if [[ "$mode" == --debug ]]; then
  exec lldb -- "$binary"
fi
if [[ "$mode" == --verify-panel ]]; then
  /usr/bin/open -n "$app" --args --verify-panel
  sleep 5
  /usr/bin/log show --last 5s --style compact \
    --predicate 'subsystem == "local.hanjie.PulseBar" AND eventMessage BEGINSWITH "Panel visible:"' |
    grep -E 'Panel visible: (true|1) size: 286 x [1-9][0-9]*' || {
      echo "未检测到面板，请确认有可显示的播放会话，验证期间请勿点击其他窗口。" >&2
      exit 1
    }
  exit
fi

/usr/bin/open -n "$app"
case "$mode" in
  --verify)
    sleep 2
    for pid in $(pgrep -x PulseBar); do
      if [[ "$(ps -p "$pid" -o comm=)" == "$binary" ]] && pgrep -P "$pid" -x perl >/dev/null; then
        echo "PulseBar 已启动，播放监听进程运行中 (PID $pid)"
        exit 0
      fi
    done
    echo "未检测到 PulseBar 或播放监听进程" >&2
    exit 1 ;;
  --logs) exec /usr/bin/log stream --info --style compact --predicate 'process == "PulseBar"' ;;
  --telemetry) exec /usr/bin/log stream --info --style compact --predicate 'subsystem == "local.hanjie.PulseBar"' ;;
esac
