#!/bin/bash
# Fcitx5 的停止、启动和恢复只在这里实现。
#   无参数     安装、升级后以 root 运行：重启正在运行的 Fcitx5，并恢复上次失败的会话
#   --removed  卸载后以 root 运行：重启但不等待插件
#   --ensure   应用以当前用户运行：本该运行却没有运行时启动。0 已就绪，1 失败，3 不需要处理
#   --check    同上，但只判断不启动。0 应恢复，3 不需要
# 已有的 Fcitx5 进程不接管，其他输入法的会话不处理，仍在退出的 Fcitx5 不强制结束。
# 在用户服务中以前台模式运行，避免安装结束后守护进程跟着安装器退出。

RUNTIME_ROOT=${NEXTALK_RUNTIME_ROOT:-/run/user}
FCITX5=${NEXTALK_FCITX5:-/usr/bin/fcitx5}
ADDON_CONF=${NEXTALK_ADDON_CONF:-/usr/share/fcitx5/addon/nextalk.conf}

# 停掉 fcitx5 前在用户运行时目录记下会话环境，确认新实例就绪后删除。上次停掉却没能
# 拉起时，下次安装或应用据此补起。内容为 NUL 分隔的会话变量。
PENDING_NAME=nextalk-fcitx5.pending
# v0.8.2、v0.8.3 使用的位置，不再读取。
OLD_PENDING_DIR=/run/nextalk/fcitx5-pending

# 卸载时为 1：插件已删除，启动后只确认进程在运行。
removing=0

# 旧插件可能还要等客户端 recv 超时，以 0.1 秒为单位。
EXIT_WAIT=${NEXTALK_EXIT_WAIT:-400}

# 以目标用户身份执行。root 不直接操作用户目录中的文件，以免被符号链接引到别处。
run_as() {
    local uid=$1 user=$2
    shift 2
    if [[ "$uid" == "$EUID" ]]; then
        "$@"
    elif command -v runuser >/dev/null; then
        runuser -u "$user" -- "$@"
    else
        sudo -u "$user" -- "$@"
    fi
}

# 抽象地址以 @ 开头。
has_listener() {
    awk -v path="$1" '
        $4 == "00010000" && $5 == "0001" && $6 == "01" && $8 == path { found=1 }
        END { exit !found }
    ' /proc/net/unix
}

plugin_ready() {
    local socket="$1/nextalk-fcitx5.sock"
    # 旧进程异常退出也会留下 socket 文件，必须确认存在监听者。
    [[ -S "$socket" ]] && has_listener "$socket"
}

wait_for_plugin() {
    local i
    for ((i=0; i<40; i++)); do
        if plugin_ready "$1"; then
            sleep 0.2
            plugin_ready "$1" && return 0
        fi
        sleep 0.1
    done
    return 1
}

# 旧版插件只会中断 accept，已连接客户端的 recv 最多还要等 30 秒。
# 旧进程已变成僵尸时不再持有套接字，kill -0 仍可能返回成功。
process_running() {
    local state
    [[ -r /proc/$1/stat ]] && read -r state < "/proc/$1/stat" &&
        [[ "${state##*) }" != Z* && "${state##*) }" != X* ]]
}

# 无法检查进程时按“在运行”处理，宁可不启动。
fcitx_running() {
    local other pids code=0
    pids=$(pgrep -u "$1" -x fcitx5) || code=$?
    ((code <= 1)) || return 0
    for other in $pids; do
        process_running "$other" && return 0
    done
    return 1
}

# 新实例启动后的确认。
wait_for_start() {
    if ((removing)); then
        sleep 0.5
        fcitx_running "$1"
    else
        wait_for_plugin "$2"
    fi
}

# 从标准输入读取 NUL 分隔的变量，只把需要传给 fcitx5 的会话变量放进 session 数组。
read_session() {
    local kv
    session=()
    while IFS= read -r -d '' kv; do
        case "$kv" in
            DISPLAY=*|WAYLAND_DISPLAY=*|XAUTHORITY=*|XDG_SESSION_TYPE=*|XDG_CURRENT_DESKTOP=*|LANG=*|LC_*=*|DBUS_SESSION_BUS_ADDRESS=*|XDG_RUNTIME_DIR=*|XDG_CONFIG_HOME=*|XDG_DATA_HOME=*|XDG_DATA_DIRS=*)
                session+=("$kv")
                ;;
        esac
    done
}

# session_runtime <uid> <会话变量…>
session_runtime() {
    local runtime="$RUNTIME_ROOT/$1" kv
    shift
    for kv in "$@"; do
        if [[ "$kv" == XDG_RUNTIME_DIR=* ]]; then runtime=${kv#*=}; fi
    done
    echo "$runtime"
}

# display_alive <运行时目录> <会话变量…>：会话的显示服务是否仍可连接。
display_alive() {
    local runtime=$1 kv wayland='' x11=''
    shift
    for kv in "$@"; do
        case "$kv" in
            WAYLAND_DISPLAY=*) wayland=${kv#*=} ;;
            DISPLAY=*) x11=${kv#*=} ;;
        esac
    done
    if [[ -n "$wayland" ]]; then
        [[ "$wayland" == /* ]] || wayland="$runtime/$wayland"
        has_listener "$wayland"
        return
    fi
    if [[ "$x11" =~ ^(unix)?:([0-9]+)(\.[0-9]+)?$ ]]; then
        x11="/tmp/.X11-unix/X${BASH_REMATCH[2]}"
        has_listener "$x11" || has_listener "@$x11"
        return
    fi
    # 远程显示（如 SSH 转发的 localhost:10）无法在本机确认，视为可连接。
    [[ "$x11" =~ ^.+:[0-9]+(\.[0-9]+)?$ ]]
}

# 以给定的会话环境启动 fcitx5 并确认就绪。
launch_session() {
    local uid=$1 user=$2 home runtime kv binary=$FCITX5
    shift 2
    local -a session=("$@") options=() clean=()
    home=$(getent passwd "$uid" | cut -d: -f6)
    [[ -n "$home" ]] || return 1
    runtime=$(session_runtime "$uid" "${session[@]}")
    [[ "$runtime" == /* ]] || return 1
    for kv in "${session[@]}"; do options+=("--setenv=$kv"); done
    clean=(env -i "HOME=$home" "USER=$user" "LOGNAME=$user" PATH=/usr/local/bin:/usr/bin:/bin
        "XDG_RUNTIME_DIR=$runtime" "DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus" "${session[@]}")

    # 新实例会一直持有标准输出，不断开的话读取本脚本输出的调用者要等到它退出。
    # 桌面环境可能已经自动重新拉起输入法。
    if ! fcitx_running "$uid" &&
        command -v systemd-run >/dev/null && [[ -S "$runtime/bus" ]] &&
        run_as "$uid" "$user" "${clean[@]}" systemd-run --user --collect --quiet --property=Type=exec \
            "${options[@]}" "$FCITX5" </dev/null >/dev/null 2>&1; then
        if wait_for_start "$uid" "$runtime"; then return 0; fi
    fi
    # 没有用户服务管理器，或新实例启动后立即退出。不要重复启动仍在运行的实例。
    if ! fcitx_running "$uid"; then
        # 停掉的可能是装在 /usr/local 等处的 fcitx5，按 PATH 查找。
        if [[ -z "${NEXTALK_FCITX5:-}" && ! -x "$FCITX5" ]]; then binary=fcitx5; fi
        run_as "$uid" "$user" "${clean[@]}" "$binary" -d </dev/null >/dev/null 2>&1 || return 1
    fi
    wait_for_start "$uid" "$runtime"
}

# save_pending <uid> <用户> <运行时目录> <会话变量…>。写不进去不影响重启。
save_pending() {
    local uid=$1 user=$2 file="$3/$PENDING_NAME"
    shift 3
    printf '%s\0' "$@" | run_as "$uid" "$user" \
        sh -c 'umask 077; rm -f -- "$1" && cat >"$1"' sh "$file" 2>/dev/null || true
}

# 限制时间和大小，避免用户放置的特殊文件卡住安装。
load_pending() {
    read_session < <(run_as "$1" "$2" timeout 5 head -c 65536 -- "$3" 2>/dev/null)
}

drop_pending() {
    run_as "$1" "$2" rm -f -- "$3" 2>/dev/null || true
}

restart_session() {
    local pid=$1 uid=$2 user=$3 runtime i
    [[ -r /proc/$pid/environ ]] || return 1
    local -a session=()
    read_session < "/proc/$pid/environ" || return 1
    runtime=$(session_runtime "$uid" "${session[@]}")
    [[ "$runtime" == /* ]] || return 1
    if [[ -S "$runtime/wayland-0" && " ${session[*]}" != *" WAYLAND_DISPLAY="* ]]; then
        session+=("WAYLAND_DISPLAY=wayland-0")
    fi
    getent passwd "$uid" >/dev/null || return 1
    # 卸载后没有程序会再读标记。
    if ((!removing)); then save_pending "$uid" "$user" "$runtime" "${session[@]}"; fi
    # 等旧实例清理完套接字再启动，避免两个实例互删端点。
    if ! kill "$pid"; then
        drop_pending "$uid" "$user" "$runtime/$PENDING_NAME"
        return 1
    fi
    for ((i=0; i<EXIT_WAIT; i++)); do
        process_running "$pid" || break
        sleep 0.1
    done
    if process_running "$pid"; then
        echo "Nextalk: Fcitx5 退出超时，请在退出后运行 fcitx5 -d / Fcitx5 is still exiting, run fcitx5 -d once it has exited" >&2
        return 1
    fi
    launch_session "$uid" "$user" "${session[@]}" || return 1
    drop_pending "$uid" "$user" "$runtime/$PENDING_NAME"
}

# 上次安装停掉了 fcitx5 却没能拉起：仍无 fcitx5 且原会话还在时按原环境补起。
resume_pending() {
    local file uid user runtime
    local -a session=()
    for file in "$RUNTIME_ROOT"/*/"$PENDING_NAME"; do
        [[ -f "$file" ]] || continue
        runtime=${file%/*}
        uid=${runtime##*/}
        [[ "$uid" =~ ^[0-9]+$ ]] && user=$(id -nu "$uid" 2>/dev/null) || continue
        if ((removing)) || fcitx_running "$uid"; then
            drop_pending "$uid" "$user" "$file"
            continue
        fi
        load_pending "$uid" "$user" "$file"
        # 用户已注销而目录没有清空：新会话由桌面自行启动输入法，不再干预。
        if ! display_alive "$runtime" "${session[@]}"; then
            drop_pending "$uid" "$user" "$file"
            continue
        fi
        if launch_session "$uid" "$user" "${session[@]}"; then
            drop_pending "$uid" "$user" "$file"
            echo "Nextalk: 已恢复上次未能重启的 Fcitx5 ($user) / Restored Fcitx5"
        else
            echo "Nextalk: 无法恢复 Fcitx5 ($user)，请运行 fcitx5 -d 或重新登录 / Run fcitx5 -d or log in again" >&2
        fi
    done
}

restart_all() {
    local pid uid user pids
    # 先处理以往留下的标记，再重启本次运行前已有的实例。本次超时留下的标记
    # 要留给下次：旧进程此刻仍在，立即检查会误以为不需要恢复。
    pids=$(pgrep -x fcitx5) || true
    resume_pending
    for pid in $pids; do
        uid=$(ps -o uid= -p "$pid" | tr -d ' ')
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        user=$(id -nu "$uid") || continue
        if ((removing)); then
            if restart_session "$pid" "$uid" "$user"; then
                echo "Nextalk: 已重启 Fcitx5 ($user) / Fcitx5 restarted"
            else
                echo "Nextalk: 未能重启 Fcitx5 ($user)，请重新登录 / Could not restart Fcitx5, log in again" >&2
            fi
        elif restart_session "$pid" "$uid" "$user"; then
            echo "Nextalk: Fcitx5 插件已就绪 ($user) / Fcitx5 plugin ready"
        else
            echo "Nextalk: 无法确认 Fcitx5 插件已就绪 ($user)，请检查输入法 / Check Fcitx5 and the Nextalk addon" >&2
        fi
    done
    return 0
}

main() {
    rm -rf "$OLD_PENDING_DIR"
    restart_all
}

removed() {
    local removing=1
    restart_all
}

# 当前会话的环境变量指定的输入法：fcitx、other 或 none。桌面会给没有设置的变量补上
# ibus，因此任何一项要求 fcitx 就算 fcitx。
session_input_method() {
    local value result=none
    for value in "${GTK_IM_MODULE:-}" "${QT_IM_MODULE:-}" "${XMODIFIERS:-}"; do
        case "${value#@im=}" in
            fcitx|fcitx5) echo fcitx; return ;;
            # 这些值只表示使用显示协议或工具包自带的输入方式，没有指定输入法。
            ''|none|wayland|xim|simple|gtk-im-context-simple|compose|cedilla) ;;
            *) result=other ;;
        esac
    done
    echo "$result"
}

# --check 和 --ensure，以当前用户运行。
ensure_session() {
    local action=$1 uid=$EUID user runtime file
    local -a session=()
    user=$(id -nu) || return 3
    runtime=${XDG_RUNTIME_DIR:-}
    [[ "$runtime" == /* ]] || runtime="$RUNTIME_ROOT/$uid"
    file="$runtime/$PENDING_NAME"
    # 这里不删除标记：正在退出的旧插件也可能仍显示为在监听。
    if plugin_ready "$runtime"; then
        [[ "$action" == --ensure ]] && return 0
        return 3
    fi
    if fcitx_running "$uid" || [[ ! -x "$FCITX5" || ! -f "$ADDON_CONF" ]]; then return 3; fi
    case "$(session_input_method)" in
        fcitx) ;;
        none)
            [[ -f "$file" ]] || return 3
            load_pending "$uid" "$user" "$file"
            if ! display_alive "$(session_runtime "$uid" "${session[@]}")" "${session[@]}"; then
                if [[ "$action" == --ensure ]]; then drop_pending "$uid" "$user" "$file"; fi
                return 3
            fi
            ;;
        *)
            if [[ "$action" == --ensure ]]; then drop_pending "$uid" "$user" "$file"; fi
            return 3
            ;;
    esac
    [[ "$action" == --ensure ]] || return 0
    read_session < "/proc/$$/environ"
    launch_session "$uid" "$user" "${session[@]}" || return 1
    drop_pending "$uid" "$user" "$file"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    case "${1:-}" in
        '') main ;;
        --removed) removed ;;
        --check|--ensure) ensure_session "$1" ;;
        *)
            echo "用法 / Usage: restart-fcitx5.sh [--check | --ensure | --removed]" >&2
            exit 2
            ;;
    esac
fi
