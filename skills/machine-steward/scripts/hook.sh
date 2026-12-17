#!/bin/sh
# 开工钩子的入口：按系统分派，参数原样转给 steward 的 hook 子命令（如 --agent codex）。hooks.json 用 sh 调它，不用 bash——没装 Git Bash 的 Windows 上，bash 会去启动 WSL。
here=$(dirname "$0")
case "$(uname -s 2>/dev/null)" in
  MINGW*|MSYS*|CYGWIN*)
    script="$here/steward.ps1"
    command -v cygpath >/dev/null 2>&1 && script=$(cygpath -w "$script")
    exec powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$script" hook "$@"
    ;;
  Darwin|Linux)
    exec bash "$here/steward.sh" hook "$@"
    ;;
esac
exit 0
