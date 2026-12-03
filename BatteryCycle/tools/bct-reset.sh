#!/bin/bash
# 手动重置电池周期状态
# 用法：
#   ./bct-reset.sh            远程/本地都行，靠 Darwin 通知触发
#   ./bct-reset.sh --file     通知发不出去时用文件触发（最多 1 秒生效）
#   ./bct-reset.sh --show     只看当前状态，不重置

STATE=/var/mobile/Library/Preferences/BatteryCycleTime/state.plist
DIR=/var/mobile/Library/Preferences/BatteryCycleTime
LOG=$DIR/BatteryCycleTime.log

case "$1" in
  --show)
    echo "== 状态文件 =="
    ls -l "$STATE" 2>/dev/null || echo "  不存在"
    echo
    echo "== 当前状态 =="
    plutil -p "$STATE" 2>/dev/null || echo "  读不出来"
    echo
    echo "== 最近日志 =="
    tail -20 "$LOG" 2>/dev/null || echo "  还没有日志"
    exit 0
    ;;
  --file)
    mkdir -p "$DIR"
    touch "$DIR/.reset_request"
    echo "已写入重置标记，最多 1 秒生效"
    ;;
  *)
    if command -v notifyutil >/dev/null 2>&1; then
      notifyutil -p com.netskao.batterycycletime.reset
      echo "已发出重置通知"
    else
      mkdir -p "$DIR"
      touch "$DIR/.reset_request"
      echo "没有 notifyutil，改用文件触发，最多 1 秒生效"
    fi
    ;;
esac
