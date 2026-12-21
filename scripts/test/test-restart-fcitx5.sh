#!/usr/bin/env bash
# 隔离安装钩子：只使用临时目录中的 Unix 套接字，不操作桌面输入法。
set -eu
cd "$(dirname "$0")/../.."
source packaging/restart-fcitx5.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# 已退出的插件也会留下同名文件。
python3 - "$work/nextalk-fcitx5.sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
PY
if plugin_ready "$work"; then echo "误判残留 socket" >&2; exit 1; fi

# 模拟有用户总线的桌面，但绝不向真实的总线发请求。
mv "$work/nextalk-fcitx5.sock" "$work/bus"
systemd-run() { exit 2; }
pgrep() { return 1; }
runuser() {
    if [[ " $* " == *' systemd-run '* ]]; then
        echo service >>"$work/calls"
        [[ "$mode" != unavailable ]] || return 1
        [[ "$mode" != exited ]] || return 0
    else
        echo daemon >>"$work/calls"
        [[ "$mode" != unavailable ]] || return 1
    fi
    python3 - "$work/nextalk-fcitx5.sock" <<'PY' &
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
s.listen()
time.sleep(10)
PY
    listener=$!
}

for mode in service exited unavailable; do
    listener=''
    : > "$work/calls"
    env -i XDG_RUNTIME_DIR="$work" DBUS_SESSION_BUS_ADDRESS="unix:path=$work/bus" sleep 30 &
    old=$!
    # 等子进程完成 exec，避免误读父进程的会话环境。
    for i in {1..100}; do
        grep -zqxF "XDG_RUNTIME_DIR=$work" "/proc/$old/environ" && break
        sleep 0.01
    done
    grep -zqxF "XDG_RUNTIME_DIR=$work" "/proc/$old/environ"
    if restart_session "$old" "$(id -u)" "$(id -un)"; then
        [[ "$mode" != unavailable ]]
        plugin_ready "$work"
    else
        [[ "$mode" == unavailable ]]
    fi
    if [[ "$mode" == service ]]; then
        [[ $(cat "$work/calls") == service ]]
    else
        [[ $(cat "$work/calls") == $'service\ndaemon' ]]
    fi
    if [[ -n "$listener" ]]; then
        kill "$listener"
        wait "$listener" || true
        rm "$work/nextalk-fcitx5.sock"
    fi
    echo "通过 $mode"
done
