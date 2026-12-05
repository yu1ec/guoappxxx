#!/usr/bin/env bash
# 启动 Android 模拟器，把本机 7890 代理映射进虚拟机，然后可选跑 Flutter。
# 用法：
#   scripts/run_android_dev.sh              # 只启动模拟器并映射代理
#   scripts/run_android_dev.sh run          # 再 flutter run（默认全剧视界 quanjushijie）
#   scripts/run_android_dev.sh run --duanjushijie
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck disable=SC1091
source "$root/scripts/dev_env.sh"

avd_name="${AVD_NAME:-Pixel_8_API_36}"
emulator_bin="$ANDROID_HOME/emulator/emulator"
adb_bin="$ANDROID_HOME/platform-tools/adb"
watchdog_pid_file="$root/build/android-emulator-watchdog.pid"

_stop_android_gradle() {
  if [[ -x "$root/android/gradlew" ]]; then
    (cd "$root/android" && ./gradlew --stop >/dev/null 2>&1) || true
  fi
}

# 模拟器窗口关掉后，Flutter/Gradle 往往仍在跑；后台盯住 adb，断开就 gradlew --stop。
_ensure_emulator_watchdog() {
  local serial="$1"
  mkdir -p "$root/build"
  if [[ -f "$watchdog_pid_file" ]]; then
    read -r old_pid old_serial <"$watchdog_pid_file" || true
    if [[ "${old_serial:-}" == "$serial" && -n "${old_pid:-}" ]] && kill -0 "$old_pid" 2>/dev/null; then
      return
    fi
    kill "$old_pid" 2>/dev/null || true
  fi
  nohup bash -c '
    serial="$1"
    adb_bin="$2"
    root="$3"
    pf="$4"
    while "$adb_bin" -s "$serial" get-state 2>/dev/null | grep -qx device; do
      sleep 3
    done
    echo "模拟器 $serial 已关闭，正在停止 Gradle 守护进程 …" >&2
    (cd "$root/android" && ./gradlew --stop) 2>/dev/null || true
    pkill -INT -f "flutter_tools.snapshot run -d ${serial}" 2>/dev/null || true
    rm -f "$pf"
  ' _ "$serial" "$adb_bin" "$root" "$watchdog_pid_file" >/dev/null 2>&1 &
  echo "$! $serial" >"$watchdog_pid_file"
  disown || true
}

if [[ ! -x "$emulator_bin" ]]; then
  echo "未找到 Android Emulator，请先安装：$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager emulator" >&2
  exit 1
fi

device="$("$adb_bin" devices 2>/dev/null | awk '/emulator-/{print $1; exit}')"
if [[ -z "$device" ]]; then
  if ! "$emulator_bin" -list-avds | grep -qx "$avd_name"; then
    echo "找不到虚拟机 $avd_name。请先创建 AVD。" >&2
    exit 1
  fi
  echo "启动虚拟机 $avd_name …"
  mkdir -p "$root/build"
  # nohup + disown：避免启动脚本退出时把模拟器一起杀掉
  nohup "$emulator_bin" -avd "$avd_name" -netdelay none -netspeed full -gpu auto \
    >"$root/build/emulator.log" 2>&1 </dev/null &
  disown || true
  "$adb_bin" wait-for-device
  echo "等待系统启动完成 …"
  for _ in $(seq 1 90); do
    if [[ "$("$adb_bin" shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" == "1" ]]; then
      break
    fi
    sleep 2
  done
  device="$("$adb_bin" devices 2>/dev/null | awk '/emulator-/{print $1; exit}')"
fi

if [[ -z "$device" ]]; then
  echo "模拟器未就绪，日志：$root/build/emulator.log" >&2
  exit 1
fi

_ensure_emulator_watchdog "$device"

echo "映射本机代理 127.0.0.1:7890 → 模拟器 $device"
"$adb_bin" -s "$device" reverse tcp:7890 tcp:7890
"$adb_bin" -s "$device" reverse --list || true
echo "应用内若需走代理：设置 → 网络与下载 → 手动代理 → http://127.0.0.1:7890"
echo "（模拟器访问宿主机也可用 http://10.0.2.2:7890，不必 reverse）"

cmd="${1:-}"
if [[ "$cmd" == "run" ]]; then
  shift
  all_sources=true
  flutter_args=()
  for arg in "$@"; do
    if [[ "$arg" == "--all-sources" ]]; then
      all_sources=true
    elif [[ "$arg" == "--duanjushijie" ]]; then
      all_sources=false
    else
      flutter_args+=("$arg")
    fi
  done
  native_args=(--platform android --abi arm64-v8a)
  dart_define=()
  if $all_sources; then
    native_args+=(--all-sources)
    dart_define+=(--dart-define=ALL_SOURCES=true)
  fi
  python3 "$root/scripts/build_native.py" "${native_args[@]}"
  (cd "$root" && flutter pub get --enforce-lockfile)
  trap '_stop_android_gradle' EXIT INT TERM
  flutter run -d "$device" "${dart_define[@]}" "${flutter_args[@]}"
fi
