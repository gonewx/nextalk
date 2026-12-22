#!/usr/bin/env bash
# 隔离安装钩子：只使用临时目录中的 Unix 套接字，不操作桌面输入法。
set -eu
cd "$(dirname "$0")/../.."
uid=$(id -u) user=$(id -un)
root=$(mktemp -d)
# 与真实布局一致：<运行时根目录>/<uid>。
work="$root/run/$uid"
marker="$work/nextalk-fcitx5.pending"
mkdir -p "$work" "$root/bin"
cleanup() {
    local pid
    # 不显示被结束的后台任务。
    exec 2>/dev/null
    # 只结束本测试记录过的进程。
    while read -r pid; do kill -9 "$pid" 2>/dev/null || true; done <"$root/started"
    rm -rf "$root"
}
: >"$root/started"
trap cleanup EXIT
trap 'echo "失败：第 $LINENO 行" >&2' ERR
export NEXTALK_RUNTIME_ROOT="$root/run" NEXTALK_FCITX5="$root/bin/fcitx5" NEXTALK_ADDON_CONF="$root/nextalk.conf"
: >"$NEXTALK_ADDON_CONF"

# 在后台监听一个套接字，不占用调用者的输出。
cat >"$root/listen.py" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1].replace("@", "\0", 1))
s.listen()
time.sleep(float(sys.argv[2]))
PY
listen() {
    python3 "$root/listen.py" "$1" 600 </dev/null >/dev/null 2>&1 &
    listener=$!
    echo "$listener" >>"$root/started"
    for i in {1..200}; do
        awk -v path="$1" '$4 == "00010000" && $8 == path { found=1 } END { exit !found }' /proc/net/unix && return 0
        sleep 0.05
    done
    echo "测试监听者没有启动" >&2
    return 1
}
stop_listener() {
    kill "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
}
listen "$work/wayland-test"
display=$listener

# 独立运行脚本时使用的替身。脚本会用固定 PATH 清空环境，因此假的 fcitx5 写死路径。
cat >"$root/bin/pgrep" <<SH
#!/bin/bash
cat "$root/pids" 2>/dev/null
[[ -s "$root/pids" ]]
SH
cat >"$root/bin/fcitx5" <<SH
#!/bin/bash
echo "daemon \$*" >>"$root/calls"
printf '%s\n' "\${WAYLAND_DISPLAY:-}" >"$root/launched-display"
[[ ! -e "$root/broken" ]] || exit 1
if [[ -e "$root/no-plugin" ]]; then
    sleep 600 &
    echo \$! | tee -a "$root/started" >"$root/pids"
    exit 0
fi
# 与真实守护进程一样继承标准输出，且比调用者活得更久。
python3 "$root/listen.py" "$work/nextalk-fcitx5.sock" 30 &
echo \$! >"$root/plugin-pid"
echo \$! >>"$root/started"
SH
for name in systemd-run runuser sudo; do
    printf '#!/bin/bash\necho "unexpected %s" >>"%s"\nexit 1\n' "$name" "$root/calls" >"$root/bin/$name"
done
chmod +x "$root"/bin/*

source packaging/restart-fcitx5.sh
OLD_PENDING_DIR="$root/old-pending"

# 已退出的插件也会留下同名文件。
python3 - "$work/nextalk-fcitx5.sock" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX)
s.bind(sys.argv[1])
PY
if plugin_ready "$work"; then echo "误判残留 socket" >&2; exit 1; fi
rm "$work/nextalk-fcitx5.sock"

# ---- 应用入口：作为独立进程运行。运行时目录中没有 bus，不会走到用户服务管理器 ----

entry() {
    local action=$1
    shift
    command env -i PATH="$root/bin:/usr/bin:/bin" XDG_RUNTIME_DIR="$work" \
        NEXTALK_RUNTIME_ROOT="$NEXTALK_RUNTIME_ROOT" NEXTALK_FCITX5="$NEXTALK_FCITX5" \
        NEXTALK_ADDON_CONF="$NEXTALK_ADDON_CONF" "$@" /bin/bash packaging/restart-fcitx5.sh "$action"
}
# expect <退出码> <启动次数> <入口> [环境变量…]
expect() {
    local want=$1 starts=$2 code=0
    shift 2
    : >"$root/calls"
    entry "$@" >"$root/output" 2>&1 || code=$?
    status=$(cat "$root/output")
    if [[ $code != "$want" || $(wc -l <"$root/calls") != "$starts" ]] || grep -q unexpected "$root/calls"; then
        echo "$*：退出码 $code（应为 $want），启动记录：" >&2
        cat "$root/calls" "$root/output" >&2
        return 1
    fi
}
stop_plugin() {
    kill "$(cat "$root/plugin-pid")"
    rm -f "$root/plugin-pid" "$work/nextalk-fcitx5.sock"
}
mark() { printf '%s\0' "XDG_RUNTIME_DIR=$work" "$@" >"$marker"; }

listen "$work/nextalk-fcitx5.sock"
expect 0 0 --ensure GTK_IM_MODULE=fcitx
# 状态词是应用读取的全部输出。
[[ "$status" == listening ]]
expect 3 0 --check GTK_IM_MODULE=fcitx
stop_listener "$listener"
rm "$work/nextalk-fcitx5.sock"
echo "通过 ensure 已就绪"

expect 0 0 --check GTK_IM_MODULE=fcitx
# 只判断，不改动标记。
mark WAYLAND_DISPLAY=gone
expect 3 0 --check
[[ -f "$marker" ]]
mark WAYLAND_DISPLAY=wayland-test
expect 0 0 --check
[[ -f "$marker" ]]
rm "$marker"
expect 3 0 --check
echo "通过 check"

for setting in GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx; do
    expect 0 1 --ensure "$setting" WAYLAND_DISPLAY=wayland-test
    [[ "$status" == started ]]
    plugin_ready "$work"
    [[ $(cat "$root/launched-display") == wayland-test && ! -e "$marker" ]]
    stop_plugin
done
# GNOME 会给没有设置的变量补上 ibus，只要有一项要求 fcitx 就仍按 fcitx 处理。
expect 0 1 --ensure GTK_IM_MODULE=fcitx XMODIFIERS=@im=ibus
stop_plugin
echo "通过 ensure 恢复"

mark WAYLAND_DISPLAY=wayland-test
expect 0 1 --ensure WAYLAND_DISPLAY="$work/wayland-test"
# 启动时用当前会话的变量，不用标记里的旧值。
[[ $(cat "$root/launched-display") == "$work/wayland-test" && ! -e "$marker" ]]
stop_plugin
expect 3 0 --ensure
echo "通过 ensure 仅有标记"

for setting in GTK_IM_MODULE=ibus QT_IM_MODULE=ibus XMODIFIERS=@im=ibus; do
    mark WAYLAND_DISPLAY=wayland-test
    expect 3 0 --ensure "$setting"
    [[ "$status" == not-needed ]]
    # 这些变量可能是 GNOME 填入的，不能证明用户换了输入法，标记留给下次安装。
    [[ -f "$marker" ]]
done
rm "$marker"
echo "通过 ensure 改用 ibus"

# 套接字文件还在但没有监听者，和完全没有显示信息，都算过期。
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$work/wayland-gone"
for setting in WAYLAND_DISPLAY=wayland-gone WAYLAND_DISPLAY=missing DISPLAY=:97531 LANG=C; do
    mark "$setting"
    expect 3 0 --ensure
    [[ ! -e "$marker" ]]
done
echo "通过 ensure 标记过期"

listen "@/tmp/.X11-unix/X97531"
for name in :97531 :97531.0 unix:97531 remote:97532; do
    display_alive "$work" "DISPLAY=$name"
done
stop_listener "$listener"
if display_alive "$work" DISPLAY=:97531; then exit 1; fi
echo "通过 X11 显示判断"

sleep 600 &
echo $! | tee -a "$root/started" >"$root/pids"
mark WAYLAND_DISPLAY=wayland-test
expect 3 0 --ensure GTK_IM_MODULE=fcitx
expect 3 0 --check GTK_IM_MODULE=fcitx
# 它可能正是安装时没能及时退出的旧进程，标记要留到它退出之后。
[[ -f "$marker" ]]
kill "$(cat "$root/pids")"
rm "$root/pids" "$marker"
echo "通过 ensure 已有进程"

expect 3 0 --ensure GTK_IM_MODULE=fcitx NEXTALK_FCITX5="$root/missing"
expect 3 0 --ensure GTK_IM_MODULE=fcitx NEXTALK_ADDON_CONF="$root/missing"
# 无法检查进程时宁可不启动。
mv "$root/bin/pgrep" "$root/pgrep"
printf '#!/bin/bash\nexit 2\n' >"$root/bin/pgrep"
chmod +x "$root/bin/pgrep"
expect 3 0 --ensure GTK_IM_MODULE=fcitx
mv "$root/pgrep" "$root/bin/pgrep"
echo "通过 ensure 缺少文件"

touch "$root/broken"
mark WAYLAND_DISPLAY=wayland-test
expect 1 1 --ensure GTK_IM_MODULE=fcitx
[[ "$status" == failed && -f "$marker" ]]
rm "$root/broken"
# 进程已启动但一直没有插件。
touch "$root/no-plugin"
expect 1 1 --ensure GTK_IM_MODULE=fcitx
[[ "$status" == not-ready && -f "$marker" ]]
kill "$(cat "$root/pids")"
rm "$root/no-plugin" "$root/pids" "$marker"
echo "通过 ensure 启动失败"

: >"$root/calls"
export root work
export -f entry
timeout 8 bash -c 'x=$(entry --ensure GTK_IM_MODULE=fcitx 2>&1)'
kill -0 "$(cat "$root/plugin-pid")"
[[ $(wc -l <"$root/calls") == 1 ]]
stop_plugin
echo "通过 ensure 立即返回"

expect 2 0 --unknown
echo "通过 未知参数"

# 安装和卸载入口的分派。旧标记目录在 /run 下，换成临时目录再运行。
sed "s#^OLD_PENDING_DIR=.*#OLD_PENDING_DIR=$root/old-pending#" packaging/restart-fcitx5.sh >"$root/entry.sh"
grep -qxF "OLD_PENDING_DIR=$root/old-pending" "$root/entry.sh"
if grep -v '^#' "$root/entry.sh" | grep -q /run/nextalk; then exit 1; fi
dispatch() {
    : >"$root/calls"
    command env -i PATH="$root/bin:/usr/bin:/bin" NEXTALK_RUNTIME_ROOT="$NEXTALK_RUNTIME_ROOT" \
        NEXTALK_FCITX5="$NEXTALK_FCITX5" NEXTALK_ADDON_CONF="$NEXTALK_ADDON_CONF" /bin/bash "$root/entry.sh" "$@"
}
mkdir "$root/old-pending"
mark WAYLAND_DISPLAY=wayland-test
dispatch --removed
[[ ! -s "$root/calls" && ! -e "$marker" && -d "$root/old-pending" ]]
mark WAYLAND_DISPLAY=wayland-test
dispatch >"$root/output"
grep -q '已恢复' "$root/output"
[[ $(wc -l <"$root/calls") == 1 && ! -e "$marker" && ! -e "$root/old-pending" ]]
stop_plugin
echo "通过 安装和卸载入口"

# ---- 安装和卸载入口：直接调用函数 ----

# 脚本用外部命令切换用户，函数替身截不住，另用 PATH 中的替身兜底。
PATH="$root/bin:$PATH"

# 模拟有用户总线的桌面，但绝不向真实的总线发请求。脚本经 env -i 启动程序，在此截住。
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$work/bus"
systemd-run() { echo unexpected >>"$work/calls"; return 1; }
running=''
pgrep() {
    [[ -n "$running" ]] && process_running "$running" || return 1
    echo "$running"
}
env() {
    if [[ " $* " == *' systemd-run '* ]]; then
        echo service >>"$work/calls"
        [[ "$mode" != unavailable ]] || return 1
        [[ "$mode" != exited ]] || return 0
    else
        echo daemon >>"$work/calls"
        [[ "$mode" != unavailable ]] || return 1
    fi
    if [[ "$mode" == removed ]]; then
        # 插件已经删除，只有进程，没有套接字。
        sleep 600 &
        listener=$!
        running=$listener
    else
        python3 "$root/listen.py" "$work/nextalk-fcitx5.sock" 600 &
        listener=$!
    fi
    echo "$listener" >>"$root/started"
}
# 启动带会话环境的旧进程，等它完成 exec，避免误读父进程的环境。
start_old() {
    command env -i XDG_RUNTIME_DIR="$work" DBUS_SESSION_BUS_ADDRESS="unix:path=$work/bus" \
        WAYLAND_DISPLAY=wayland-test SECRET_TOKEN=do-not-save "$@" &
    old=$!
    echo "$old" >>"$root/started"
    for i in {1..200}; do
        grep -zqxF "XDG_RUNTIME_DIR=$work" "/proc/$old/environ" 2>/dev/null &&
            [[ $(cat "/proc/$old/comm") == sleep ]] && return 0
        sleep 0.05
    done
    return 1
}

for mode in service exited unavailable; do
    listener=''
    : > "$work/calls"
    start_old sleep 30
    if restart_session "$old" "$uid" "$user"; then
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
        [[ -f "$marker" ]]
    else
        [[ ! -e "$marker" ]]
    fi
    if [[ -n "$listener" ]]; then
        stop_listener "$listener"
        rm "$work/nextalk-fcitx5.sock"
    fi
    echo "通过 $mode"
done

# 标记只给本人读，只含白名单中的会话变量，没有时间戳。
[[ $(stat -c %a "$marker") == 600 ]]
[[ $(tr '\0' '\n' <"$marker" | sort) == "$(printf '%s\n' "DBUS_SESSION_BUS_ADDRESS=unix:path=$work/bus" "WAYLAND_DISPLAY=wayland-test" "XDG_RUNTIME_DIR=$work" | sort)" ]]
# 旧文件权限过宽或是符号链接时，不沿用也不跟随。
echo untouched >"$root/victim"
chmod 644 "$root/victim"
cp -p "$marker" "$root/saved"
ln -sf "$root/victim" "$marker"
save_pending "$uid" "$user" "$work" "WAYLAND_DISPLAY=wayland-test"
[[ ! -L "$marker" && $(stat -c %a "$marker") == 600 && $(cat "$root/victim") == untouched ]]
# 删除旧文件之后、写入之前被植入链接时放弃写入，不跟随。
(
    mkdir "$root/race"
    printf '#!/bin/bash\n/bin/rm "$@"\nln -s "%s" "%s"\n' "$root/victim" "$marker" >"$root/race/rm"
    chmod +x "$root/race/rm"
    PATH="$root/race:$PATH"
    save_pending "$uid" "$user" "$work" "WAYLAND_DISPLAY=wayland-test"
)
[[ -L "$marker" && $(cat "$root/victim") == untouched ]]
rm "$marker"
cp -p "$root/saved" "$marker"
echo "通过 标记权限"

# 目标用户不是当前用户时，标记的读、写、删都交给 runuser，没有时用 sudo。
(
    mkdir "$root/switch"
    printf '#!/bin/bash\necho "runuser $1 $2 $3" >>"%s"\ncat >/dev/null\n' "$root/identity" >"$root/switch/runuser"
    chmod +x "$root/switch/runuser"
    PATH="$root/switch:$PATH"
    other=$((uid + 1))
    save_pending "$other" somebody "$work" A=1
    load_pending "$other" somebody "$marker" </dev/null
    drop_pending "$other" somebody "$marker" </dev/null
    [[ $(cat "$root/identity") == $'runuser -u somebody --\nrunuser -u somebody --\nrunuser -u somebody --' ]]
)
cmp "$root/saved" "$marker"
echo "通过 以目标用户操作标记"

# 读取时再过滤一次，标记中的其他变量不会传给 fcitx5。
printf '%s\0' LD_PRELOAD=/tmp/x.so "XDG_RUNTIME_DIR=$work" PATH=/tmp >"$marker"
load_pending "$uid" "$user" "$marker"
[[ "${session[*]}" == "XDG_RUNTIME_DIR=$work" ]]
cp -p "$root/saved" "$marker"
echo "通过 标记白名单"

# 上次安装留下的标记：显示服务仍在时按原环境补起并删除标记。
mode=service listener=''
: > "$work/calls"
resume_pending
[[ $(cat "$work/calls") == service ]]
plugin_ready "$work"
[[ ! -e "$marker" ]]
stop_listener "$listener"
rm "$work/nextalk-fcitx5.sock"
echo "通过 恢复标记"

# 显示服务已不在（注销后运行时目录没有清空）的旧标记直接丢弃，不启动输入法。
mark WAYLAND_DISPLAY=wayland-gone
: > "$work/calls"
resume_pending
[[ ! -s "$work/calls" && ! -e "$marker" ]]
echo "通过 丢弃过期标记"

# 重现 0.8.0 事故：旧实例迟迟不退出，脚本超时放弃。标记必须留到下一次安装，
# 届时旧实例已退出，按原环境补起。
EXIT_WAIT=5
start_old bash -c 'trap "" TERM; exec sleep 600'
running=$old
mode=service listener=''
: > "$work/calls"
mkdir -p "$OLD_PENDING_DIR"
: >"$OLD_PENDING_DIR/$uid"
main 2>/dev/null
[[ ! -s "$work/calls" && -f "$marker" ]]
# v0.8.2、v0.8.3 的旧标记目录不再使用。
[[ ! -e "$OLD_PENDING_DIR" ]]
kill -9 "$old"
wait "$old" 2>/dev/null || true
main
[[ $(cat "$work/calls") == service && ! -e "$marker" ]]
plugin_ready "$work"
stop_listener "$listener"
rm "$work/nextalk-fcitx5.sock"
echo "通过 超时后下次安装恢复"

# 卸载：插件已删除，只确认新进程在运行。以往留下的标记一并清除。
start_old sleep 30
running=$old
mode=removed listener=''
: > "$work/calls"
mark WAYLAND_DISPLAY=wayland-test
removed >"$root/output" 2>&1
[[ $(cat "$work/calls") == service && ! -e "$marker" ]]
if process_running "$old"; then exit 1; fi
grep -q "已重启.*restarted" "$root/output"
stop_listener "$listener"
echo "通过 removed"

start_old bash -c 'trap "" TERM; exec sleep 600'
running=$old
: > "$work/calls"
removed >"$root/output" 2>&1
process_running "$old"
[[ ! -s "$work/calls" && ! -e "$marker" ]]
grep -q '退出超时' "$root/output"
kill -9 "$old"
wait "$old" 2>/dev/null || true
echo "通过 removed 不强杀"

# ---- 以 root 运行：在 bwrap 的命名空间中，/run 为空，不影响本机 ----

cat >"$root/as-root.sh" <<'SH'
set -eu
root=$1
trap 'echo "失败：root 用例第 $LINENO 行" >&2' ERR
[[ $EUID == 0 ]]
export NEXTALK_RUNTIME_ROOT="$root/root-run" NEXTALK_FCITX5="$root/bin/fcitx5" NEXTALK_ADDON_CONF="$root/nextalk.conf"
export NEXTALK_EXIT_WAIT=50 PATH="$root/bin:/usr/bin:/bin"
evil="$root/evil"
mkdir -p "$evil" "$root/root-run/0" "$root/root-run/65534"
: >"$root/calls"
python3 -c 'import socket, sys; socket.socket(socket.AF_UNIX).bind(sys.argv[1])' "$evil/bus"
echo 'DISPLAY=remote:1' | tr '\n' '\0' | tee "$root/root-run/0/nextalk-fcitx5.pending" >"$root/root-run/65534/nextalk-fcitx5.pending"
# 名为 fcitx5 的符号链接，指向别的程序，环境由启动者控制。
ln -s "$(readlink -f "$(command -v python3)")" "$evil/fcitx5"
impostor() {
    env -i XDG_RUNTIME_DIR="$1" DISPLAY=remote:1 DBUS_SESSION_BUS_ADDRESS="unixexec:path=$root/payload" \
        "$evil/fcitx5" -c 'import time; time.sleep(600)' &
    old=$!
    echo "$old" >"$root/pids"
    for i in {1..200}; do
        [[ $(cat "/proc/$old/comm") == fcitx5 ]] && return 0
        sleep 0.05
    done
    return 1
}
# 没有停止、没有启动、没有切换用户，也没有写入标记。
untouched() {
    kill -0 "$old"
    [[ ! -s "$root/calls" && -s "$root/root-run/0/nextalk-fcitx5.pending" && -s "$root/root-run/65534/nextalk-fcitx5.pending" ]]
    [[ $(ls "$evil") == $'bus\nfcitx5' ]]
}

# 真实路径：完整运行脚本，uid 从 /proc 读取。
impostor "$evil"
for action in '' --removed; do
    bash packaging/restart-fcitx5.sh $action >"$root/output" 2>&1
    untouched
    grep -q '跳过.*Skipped' "$root/output"
done
code=0
XDG_RUNTIME_DIR="$evil" GTK_IM_MODULE=fcitx bash packaging/restart-fcitx5.sh --ensure >"$root/output" || code=$?
[[ $code == 3 && $(cat "$root/output") == not-needed ]]
untouched
echo "通过 root 冒名进程"

source packaging/restart-fcitx5.sh
# 最后一道防线：root 身份下不替 root 执行任何带用户环境的命令。
if run_as 0 root touch "$root/ran"; then exit 1; fi
[[ ! -e "$root/ran" ]]

# 命名空间里只有一个 uid，混合身份用内核格式的 status 文件检查。/proc/.. 即根目录。
check_ids() {
    printf 'Name:\tfcitx5\nUid:\t%s\nGid:\t0\t0\t0\t0\n' "$1" >"$root/status"
    trusted_uid "..$root" 2>>"$root/output"
}
[[ $(check_ids $'65534\t65534\t65534\t65534') == 65534 ]]
for ids in $'0\t0\t0\t0' $'65534\t0\t0\t0' $'0\t65534\t65534\t65534' $'65534\t1\t1\t1' $'65534\t1\t65534\t65534' \
    $'65534\t65534\t0\t65534' $'65534\t65534\t65534\t0' ''; do
    if [[ -n $(check_ids "$ids") ]]; then exit 1; fi
done
echo "通过 root 身份不一致的进程"

# 目录属于 uid 0，进程和标记却声称属于 65534。
trusted_uid() { echo 65534; }
main >"$root/output" 2>&1
untouched
grep -q '目录.*directory' "$root/output"
removed >"$root/output" 2>&1
untouched
mv "$root/pids" "$root/pids.saved"
if launch_session 65534 nobody "XDG_RUNTIME_DIR=$evil" 2>/dev/null; then exit 1; fi
mv "$root/pids.saved" "$root/pids"
untouched
echo "通过 root 他人的运行时目录"

# 对照：身份和目录都一致时会停止原进程，并切换到该用户启动。/usr 在命名空间中属于 65534。
kill "$old"
impostor /usr
main >"$root/output" 2>&1
if process_running "$old"; then exit 1; fi
grep -q 'unexpected runuser' "$root/calls"
echo "通过 root 正常进程"

# 管理员的终端：以用户身份启动的程序不能打开它，否则可能借此注入按键。
rm "$root/pids"
mkdir "$root/terminal"
cat >"$root/terminal/runuser" <<STUB
#!/bin/bash
if (: </dev/tty) 2>/dev/null; then terminal=attached; else terminal=detached; fi
[[ " \$* " == *' systemd-run '* ]] && kind=service || kind=daemon
echo "\$kind \$terminal" >>"$root/calls"
[[ \$kind == daemon && ! -e "$root/broken" ]] || exit 7
# fcitx5 -d 自己也会脱离会话。
$(command -v setsid) sleep 600 &
echo \$! >"$root/pids"
STUB
chmod +x "$root/terminal/runuser"
cat >"$root/terminal.sh" <<'INNER'
set -eu
: </dev/tty
source packaging/restart-fcitx5.sh
# 目录归属已单独验证，这里需要一个有用户总线的目录，两种启动方式才都会走到。
runtime_owned() { return 0; }
removing=1
launch_session 65534 nobody "XDG_RUNTIME_DIR=$1/evil"
INNER
in_terminal() {
    : >"$root/calls"
    PATH="$root/terminal:$PATH" python3 -c '
import os, pty, sys
sys.exit(os.waitstatus_to_exitcode(pty.spawn(sys.argv[1:])))' bash "$root/terminal.sh" "$root" </dev/null
}
in_terminal
[[ $(cat "$root/calls") == $'service detached\ndaemon detached' ]]
# 终端关闭后守护进程仍在运行。
sleep 0.5
process_running "$(cat "$root/pids")"
rm "$root/pids"
# 失败的退出码照常传回。
touch "$root/broken"
if in_terminal; then exit 1; fi
rm "$root/broken"
# setsid 不可用时仍能启动。
printf '#!/bin/bash\nexit 127\n' >"$root/terminal/setsid"
chmod +x "$root/terminal/setsid"
in_terminal
[[ $(tail -n 1 "$root/calls") == daemon* ]]
process_running "$(cat "$root/pids")"
echo "通过 root 终端隔离"
SH
sandbox=(bwrap --unshare-user --uid 0 --gid 0 --unshare-pid --die-with-parent --ro-bind / / --dev /dev --proc /proc
    --tmpfs /run --bind "$root" "$root")
# 脚本用固定 PATH 启动程序，把系统中的 systemd-run 也换成替身。
if [[ -e /usr/bin/systemd-run ]]; then sandbox+=(--ro-bind "$root/bin/systemd-run" /usr/bin/systemd-run); fi
rm -f "$root/pids"
if "${sandbox[@]}" true 2>/dev/null; then
    "${sandbox[@]}" bash "$root/as-root.sh" "$root"
    rm -f "$root/pids"
else
    echo "跳过 root 用例：bwrap 不可用" >&2
fi

# ---- 三种包的安装脚本 ----

scripts="$root/scripts"
mkdir "$scripts"
cp packaging/deb/{postinst,prerm,postrm} packaging/restart-fcitx5.sh "$scripts/"
cp packaging/arch/nextalk.install "$scripts/arch"
for section in posttrans preun postun; do
    # 取出一段脚本，并还原模板中的 %% 转义。
    awk -v name="%$section" '
        /^%[a-z]/ { inside = ($1 == name); next }
        inside { gsub(/%%/, "%"); print }
    ' packaging/rpm/nextalk.spec.template >"$scripts/rpm-$section"
    [[ -s "$scripts/rpm-$section" ]]
done
for file in "$scripts"/*; do
    bash -n "$file"
    if grep -Eq 'kill +-(9|KILL|s)' "$file"; then echo "${file##*/} 强制结束进程" >&2; exit 1; fi
done
echo "通过 安装脚本语法"

# 实际执行各包的卸载脚本。先把系统路径换成临时目录，确认没有遗漏再运行。
mkdir "$root/opt"
for file in prerm postrm arch rpm-preun rpm-postun; do
    sed -i "s#/usr/bin/nextalk#$root/usr-bin#g; s#/run/nextalk#$root/run-nextalk#g; s#/opt/nextalk#$root/opt#g" "$scripts/$file"
    if grep -v '^ *#' "$scripts/$file" | grep -E '(^|[^A-Za-z0-9_.-])/(usr|opt|run|etc|var)/' >&2; then exit 1; fi
done
package() {
    local step=$1
    case "$step" in
        deb-before) set -- "$scripts/prerm" remove ;;
        deb-after) set -- "$scripts/postrm" remove ;;
        deb-upgrade-before) set -- "$scripts/prerm" upgrade 9 ;;
        deb-upgrade-after) set -- "$scripts/postrm" upgrade 9 ;;
        rpm-before) set -- "$scripts/rpm-preun" 0 ;;
        rpm-after) set -- "$scripts/rpm-postun" 0 ;;
        rpm-upgrade-before) set -- "$scripts/rpm-preun" 1 ;;
        rpm-upgrade-after) set -- "$scripts/rpm-postun" 1 ;;
        arch-before) set -- -c 'source "$1"; pre_remove' arch "$scripts/arch" ;;
        arch-after) set -- -c 'source "$1"; post_remove' arch "$scripts/arch" ;;
    esac
    command env -i PATH="$root/bin:/usr/bin:/bin" LANG=zh_CN.UTF-8 /bin/bash "$@" >"$root/output" 2>&1
}
echo 1 >"$root/pids"
for kind in deb rpm arch; do
    printf 'echo "$0 $*" >>"%s"\n' "$root/script-calls" >"$root/opt/restart-fcitx5.sh"
    : >"$root/script-calls"
    if [[ $kind != arch ]]; then
        # 升级时不复制，也不重启。
        package $kind-upgrade-before
        package $kind-upgrade-after
        [[ ! -e "$root/run-nextalk" && ! -s "$root/script-calls" ]]
    fi
    package $kind-before
    [[ $(stat -c %a "$root/run-nextalk") == 700 && $(stat -c %a "$root/run-nextalk/restart-fcitx5.sh") == 700 ]]
    # 包文件此时已删除，只能用副本。
    rm "$root/opt/restart-fcitx5.sh"
    package $kind-after
    [[ $(cat "$root/script-calls") == "$root/run-nextalk/restart-fcitx5.sh --removed" ]]
    [[ ! -e "$root/run-nextalk" ]]
    # 副本不存在时不报错，只提示重新登录。
    package $kind-before
    package $kind-after
    grep -q '重新登录' "$root/output"
    [[ ! -e "$root/run-nextalk" ]]
    [[ $(wc -l <"$root/script-calls") == 1 ]]
    echo "通过 $kind 卸载脚本"
done
