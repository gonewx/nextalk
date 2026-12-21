#!/usr/bin/env bash
# 隔离安装钩子：只使用临时目录中的 Unix 套接字，不操作桌面输入法。
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export NEXTALK_PENDING_DIR="$work/pending"
source packaging/restart-fcitx5.sh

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
    # 只有停掉后未能拉起时才留下标记。
    if [[ "$mode" == unavailable ]]; then
        [[ -f "$NEXTALK_PENDING_DIR/$(id -u)" ]]
    else
        [[ ! -e "$NEXTALK_PENDING_DIR/$(id -u)" ]]
    fi
    if [[ -n "$listener" ]]; then
        kill "$listener"
        wait "$listener" || true
        rm "$work/nextalk-fcitx5.sock"
    fi
    echo "通过 $mode"
done

# 上次安装留下的标记：同一登录周期内按原环境补起并删除标记。
mode=service listener=''
: > "$work/calls"
resume_pending
[[ $(cat "$work/calls") == service ]]
plugin_ready "$work"
[[ ! -e "$NEXTALK_PENDING_DIR/$(id -u)" ]]
kill "$listener"
wait "$listener" || true
rm "$work/nextalk-fcitx5.sock"
echo "通过 恢复标记"

# 运行时目录已重建（重新登录）的旧标记直接丢弃，不启动输入法。
printf '%s\0' stale "XDG_RUNTIME_DIR=$work" >"$NEXTALK_PENDING_DIR/$(id -u)"
: > "$work/calls"
resume_pending
[[ ! -s "$work/calls" && ! -e "$NEXTALK_PENDING_DIR/$(id -u)" ]]
echo "通过 丢弃过期标记"

# 重现 0.8.0 事故：旧实例迟迟不退出，脚本超时放弃。标记必须留到下一次安装，
# 届时旧实例已退出，按原环境补起。
stubborn=''
pgrep() {
    [[ -n "$stubborn" ]] && process_running "$stubborn" || return 1
    echo "$stubborn"
}
EXIT_WAIT=5
env -i XDG_RUNTIME_DIR="$work" DBUS_SESSION_BUS_ADDRESS="unix:path=$work/bus" \
    bash -c 'trap "" TERM; exec sleep 30' &
stubborn=$!
for i in {1..100}; do
    grep -zqxF "XDG_RUNTIME_DIR=$work" "/proc/$stubborn/environ" 2>/dev/null && break
    sleep 0.01
done
mode=service listener=''
: > "$work/calls"
main 2>/dev/null
[[ ! -s "$work/calls" && -f "$NEXTALK_PENDING_DIR/$(id -u)" ]]
kill -9 "$stubborn"
wait "$stubborn" || true
main
[[ $(cat "$work/calls") == service && ! -e "$NEXTALK_PENDING_DIR/$(id -u)" ]]
plugin_ready "$work"
kill "$listener"
wait "$listener" || true
echo "通过 超时后下次安装恢复"
