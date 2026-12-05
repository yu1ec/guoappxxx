#!/usr/bin/env bash
# 本机开发环境：JDK 17、Android SDK、Go 国内镜像。
# 访问大陆以外网络（Google Maven、pub.dev、GitHub 等）走 Clash 混合端口。
# 用法：source scripts/dev_env.sh

_JAVA_HOME="${JAVA_HOME:-$HOME/.local/share/mise/installs/java/corretto-17.0.21.1.2}"
if [[ -d "$_JAVA_HOME" ]]; then
  export JAVA_HOME="$_JAVA_HOME"
fi
export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
export ANDROID_SDK_ROOT="$ANDROID_HOME"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/28.2.13676358}"

_proxy="${DUANJU_PROXY:-http://127.0.0.1:7890}"
export HTTP_PROXY="$_proxy"
export HTTPS_PROXY="$_proxy"
export ALL_PROXY="$_proxy"
export http_proxy="$_proxy"
export https_proxy="$_proxy"
export all_proxy="$_proxy"
export NO_PROXY="127.0.0.1,localhost,::1,.cn,localhost.localdomain"
export no_proxy="$NO_PROXY"

export GOPROXY="${GOPROXY:-https://goproxy.cn,https://goproxy.io,https://proxy.golang.org,direct}"
export GOSUMDB="${GOSUMDB:-off}"
# 避免被 IDE 沙箱改写到临时目录后重新下载 Gradle。
export GRADLE_USER_HOME="${GRADLE_USER_HOME:-$HOME/.gradle}"

_path_prepend() {
  case ":$PATH:" in
    *":$1:"*) ;;
    *) PATH="$1${PATH:+:$PATH}" ;;
  esac
}
[[ -n "${JAVA_HOME:-}" ]] && _path_prepend "$JAVA_HOME/bin"
_path_prepend "$ANDROID_HOME/platform-tools"
_path_prepend "$ANDROID_HOME/emulator"
_path_prepend "$ANDROID_HOME/cmdline-tools/latest/bin"
_path_prepend "$HOME/flutter/bin"
export PATH
unset -f _path_prepend
unset _JAVA_HOME _proxy
