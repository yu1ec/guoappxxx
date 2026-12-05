#!/usr/bin/env bash
# 手动收尾：停止 Gradle 守护进程与本项目的模拟器 watchdog。
# 若从 IDE 直接 flutter run、未跑过 run_android_dev.sh，也可单独执行本脚本。
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
source "$root/scripts/dev_env.sh"

watchdog_pid_file="$root/build/android-emulator-watchdog.pid"
if [[ -f "$watchdog_pid_file" ]]; then
  read -r wp _ <"$watchdog_pid_file" || true
  if [[ -n "${wp:-}" ]]; then
    kill "$wp" 2>/dev/null || true
  fi
  rm -f "$watchdog_pid_file"
fi

if [[ -x "$root/android/gradlew" ]]; then
  (cd "$root/android" && ./gradlew --stop) || true
fi
echo "已停止 Gradle 守护进程。"