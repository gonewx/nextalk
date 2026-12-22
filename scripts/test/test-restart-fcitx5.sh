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
# 函数替身不能由外部的 setsid 启动，脱离终端由后面的用例检查。
setsid() { shift; "$@"; }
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

# 进程名可以伪造。以下用例执行四份脚本，确认它们不碰 root 或身份不一致的进程。
real="$work/real" fakes="$work/fakes"
mkdir "$real" "$fakes" "$work/run"
cp packaging/restart-fcitx5.sh packaging/deb/{postinst,prerm,postrm} packaging/arch/nextalk.install "$real/"
for section in posttrans preun postun; do
    # 去掉 RPM 模板的转义，得到实际执行的脚本。
    awk -v start="%$section" '$1 == start { on=1; next } /^%[a-z]/ { on=0 } on' \
        packaging/rpm/nextalk.spec.template | sed 's/%%/%/g' >"$real/rpm-$section"
    [[ -s "$real/rpm-$section" ]]
done
for file in "$real"/*; do
    bash -n "$file"
    # 假进程的编号超出内核上限，信息放在临时目录中。
    sed "s|/proc/|$work/proc/|g" "$file" >"$fakes/${file##*/}"
done
echo "通过 脚本语法"

run_copy() {
    case "$2" in
        restart) bash "$1/restart-fcitx5.sh" ;;
        deb) bash "$1/postrm" remove ;;
        rpm) bash "$1/rpm-postun" 0 ;;
        arch) bash -c 'source "$1"; post_remove' _ "$1/nextalk.install" ;;
    esac
}

fail() { echo "失败 $*" >&2; exit 1; }

(
    fake_pid=4999999
    me=$(id -u)
    export work fake_pid me scene
    python3 - "$work/run/nextalk-fcitx5.sock" <<'PY'
import socket, sys
socket.socket(socket.AF_UNIX).bind(sys.argv[1])
PY
    set_uids() { printf 'Name:\tfcitx5\nUid:\t%s\t%s\t%s\t%s\nGid:\t0\t0\t0\t0\n' "$@" >"$work/proc/$fake_pid/status"; }
    pgrep() { [[ "$*" == '-x fcitx5' && -d "$work/proc/$fake_pid" ]] && echo "$fake_pid"; }
    ps() {
        local uid
        uid=$(awk '$1 == "Uid:" { print $3 }' "$work/proc/$fake_pid/status" 2>/dev/null)
        if [[ "$*" == *'uid='* ]]; then echo "${uid:-$me}"; else command id -nu "${uid:-$me}"; fi
    }
    id() {
        command id "$@" || return
        # 检查过后，编号被 root 进程占用。
        if [[ "$scene" == raced ]]; then set_uids 0 0 0 0; fi
    }
    kill() {
        if [[ "$1" == -0 ]]; then [[ -d "$work/proc/$2" ]]; return; fi
        echo "kill $*" >>"$work/calls"
        case "$scene $1" in
            "reused $fake_pid") set_uids 0 0 0 0 ;;
            "stubborn $fake_pid") ;;
            *) rm -r "$work/proc/$fake_pid" ;;
        esac
    }
    runuser() { echo "launch $2" >>"$work/calls"; }
    sudo() { runuser "$@"; }
    systemd-run() { return 1; }
    sleep() { :; }
    command() {
        case "${scene:-} $*" in 'no-setsid -v setsid'|'sudo -v runuser') return 1 ;; esac
        builtin command "$@"
    }
    export -f set_uids pgrep ps id kill setsid runuser sudo systemd-run sleep command

    prepare() {
        scene=$1
        rm -rf "$work/proc" "$NEXTALK_PENDING_DIR"
        mkdir -p "$work/proc/$fake_pid" "$work/proc/net"
        : >"$work/calls"
        printf 'x: x x 00010000 0001 01 x %s\n' "$work/run/nextalk-fcitx5.sock" >"$work/proc/net/unix"
        printf 'XDG_RUNTIME_DIR=%s\0' "$work/run" >"$work/proc/$fake_pid/environ"
        echo "$fake_pid (fcitx5) S" >"$work/proc/$fake_pid/stat"
        case "$scene" in
            root) set_uids 0 0 0 0 ;;
            real) set_uids 0 "$me" "$me" "$me" ;;
            effective) set_uids "$me" 0 0 0 ;;
            saved) set_uids "$me" "$me" 0 "$me" ;;
            fs) set_uids "$me" "$me" "$me" 0 ;;
            unreadable) ;;
            malformed) echo 'Name: fcitx5' >"$work/proc/$fake_pid/status" ;;
            *) set_uids "$me" "$me" "$me" "$me" ;;
        esac
    }
    check_copy() {
        local copy=$1 expected=$3 actual
        prepare "$2"
        run_copy "$fakes" "$copy" >"$work/output" 2>&1 || fail "$copy $scene 退出码"
        actual=$(cat "$work/calls")
        [[ "$actual" == "$expected" ]] || fail "$copy $scene：${actual//$'\n'/, }"
        [[ ! -e "$NEXTALK_PENDING_DIR/$me" && ! -e "$NEXTALK_PENDING_DIR/0" ]] || fail "$copy $scene 留下标记"
        case "$scene" in
            root|effective) grep -q '跳过.*Skipped' "$work/output" || fail "$copy $scene 没有提示" ;;
            normal|stubborn) ! grep -q '跳过' "$work/output" || fail "$copy $scene 误报" ;;
        esac
    }

    launched="launch $(command id -nu)"
    failed=''
    for copy in restart deb rpm arch; do
        for scene in root real effective saved fs unreadable malformed raced no-setsid; do
            (check_copy "$copy" "$scene" '') || failed=1
        done
        (check_copy "$copy" normal "kill $fake_pid"$'\n'"$launched") || failed=1
        [[ "$copy" != restart ]] || continue
        # 旧进程不退出时仍强制结束，但编号已换成别的进程时不能误杀。
        (check_copy "$copy" stubborn "kill $fake_pid"$'\n'"kill -9 $fake_pid"$'\n'"$launched") || failed=1
        (check_copy "$copy" reused "kill $fake_pid"$'\n'"$launched") || failed=1
    done

    # 旧版脚本可能已经为 root 留下标记。
    scene=marker
    rm -rf "$work/proc/$fake_pid"
    mkdir -p "$NEXTALK_PENDING_DIR"
    printf '%s\0' "$(runtime_id "$work/run")" "XDG_RUNTIME_DIR=$work/run" >"$NEXTALK_PENDING_DIR/0"
    : >"$work/calls"
    run_copy "$fakes" restart >/dev/null 2>&1
    if [[ -s "$work/calls" || -e "$NEXTALK_PENDING_DIR/0" ]]; then echo "失败 root 标记" >&2; failed=1; fi
    [[ -z "$failed" ]]
    echo "通过 不信任冒名进程"

    # 在真实终端中执行，用户程序由真实的 setsid 启动，不能再接触管理员的终端。
    mkdir "$work/bin"
    cat >"$work/bin/runuser" <<'STUB'
#!/bin/bash
kind=daemon terminal=detached
[[ " $* " != *' systemd-run '* ]] || kind=service
if (: </dev/tty) 2>/dev/null; then
    terminal=/dev/tty
elif [[ -t 0 || -t 1 || -t 2 ]]; then
    terminal=fd
fi
echo "${0##*/} $kind $terminal" >>"$work/calls"
# 用户服务失败后应改用守护进程，守护进程要在脚本结束后继续运行。
[[ "$kind" == daemon ]] || exit 1
exec sleep 30 &
echo "$!" >"$work/daemon"
STUB
    chmod +x "$work/bin/runuser"
    cp "$work/bin/runuser" "$work/bin/sudo"
    python3 - "$work/run/bus" <<'PY'
import socket, sys
socket.socket(socket.AF_UNIX).bind(sys.argv[1])
PY
    unset -f setsid runuser sudo
    export fakes
    export -f run_copy
    for copy in restart deb rpm arch; do
        for launcher in runuser sudo; do
            prepare "$([[ "$launcher" == sudo ]] && echo sudo || echo normal)"
            rm -f "$work/daemon"
            PATH="$work/bin:$PATH" SHELL=$(type -P bash) \
                script -qec "run_copy \"\$fakes\" $copy" /dev/null </dev/null >"$work/output" 2>&1 ||
                { echo "失败 $copy $launcher 退出码" >&2; failed=1; }
            expected="kill $fake_pid"$'\n'
            [[ "$copy" != restart ]] || expected+="$launcher service detached"$'\n'
            expected+="$launcher daemon detached"
            actual=$(cat "$work/calls")
            [[ "$actual" == "$expected" ]] ||
                { echo "失败 $copy $launcher 终端：${actual//$'\n'/, }" >&2; failed=1; }
            builtin command sleep 0.2
            if [[ -s "$work/daemon" ]] && builtin kill -0 "$(cat "$work/daemon")" 2>/dev/null; then
                builtin kill "$(cat "$work/daemon")"
            else
                echo "失败 $copy $launcher 守护进程没有继续运行" >&2
                failed=1
            fi
        done
    done
    [[ -z "$failed" ]]
)
echo "通过 脱离管理员的终端"

# 用户命名空间内的 root 进程，读取真实的 /proc。进程命名空间隔离了宿主的输入法。
namespace() {
    local uid=$1
    shift
    bwrap --unshare-all --die-with-parent --uid "$uid" --ro-bind / / --tmpfs /run \
        --proc /proc --dev /dev --bind "$work" "$work" "$@"
}
if ! command -v bwrap >/dev/null || ! namespace 0 true 2>/dev/null; then
    echo "跳过 真实 /proc 用例：bwrap 不可用或无法创建命名空间"
    exit 0
fi
ln -s "$(command -v bash)" "$work/fcitx5"
export work real
export -f run_copy
for uid in 0 "$(id -u)"; do
    for copy in restart deb rpm arch; do
        rm -rf "$NEXTALK_PENDING_DIR"
        : >"$work/calls"
        state=$(namespace "$uid" bash -c '
            runuser() { echo "launch $2" >>"$work/calls"; }
            sudo() { runuser "$@"; }
            systemd-run() { return 1; }
            setsid() { shift; "$@"; }
            export -f runuser sudo systemd-run setsid
            "$work/fcitx5" -c "sleep 60; :" &
            pid=$!
            for i in {1..100}; do
                [[ "$(pgrep -x fcitx5)" == "$pid" ]] && break
                sleep 0.05
            done
            [[ "$(pgrep -x fcitx5)" == "$pid" ]] || exit 1
            run_copy "$real" "$1" >/dev/null 2>&1
            if pgrep -x fcitx5 >/dev/null; then echo running; else echo stopped; fi
        ' _ "$copy")
        if [[ "$uid" == 0 ]]; then
            [[ "$state" == running && ! -s "$work/calls" && ! -e "$NEXTALK_PENDING_DIR/0" ]] ||
                fail "$copy 真实 root 进程：$state $(cat "$work/calls")"
        else
            [[ "$state" == stopped && "$(cat "$work/calls")" == "launch $(id -nu)"* ]] ||
                fail "$copy 真实普通进程：$state $(cat "$work/calls")"
        fi
    done
done
echo "通过 真实 /proc 中的 root 进程"
