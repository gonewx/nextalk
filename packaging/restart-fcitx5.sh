#!/bin/bash
# 安装和升级共用。只重启原先运行 Fcitx5 的用户，保留其他输入法会话。
# 在用户服务中以前台模式运行，避免安装结束后守护进程跟着安装器退出。

plugin_ready() {
    local socket="$1/nextalk-fcitx5.sock"
    # 旧进程异常退出也会留下 socket 文件，必须确认存在监听者。
    [[ -S "$socket" ]] && awk -v path="$socket" '
        $4 == "00010000" && $5 == "0001" && $6 == "01" && $8 == path { found=1 }
        END { exit !found }
    ' /proc/net/unix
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

fcitx_running() {
    local other
    while read -r other; do
        process_running "$other" && return 0
    done < <(pgrep -u "$1" -x fcitx5)
    return 1
}

restart_session() {
    local pid=$1 uid=$2 user=$3 home runtime="/run/user/$2" kv i
    home=$(getent passwd "$uid" | cut -d: -f6)
    [[ -n "$home" && -r /proc/$pid/environ ]] || return 1
    local -a session=() options=() as_user=(runuser -u "$user" --)
    if ! command -v runuser >/dev/null; then
        as_user=(sudo -u "$user" --)
    fi
    while IFS= read -r -d '' kv; do
        case "$kv" in
            DISPLAY=*|WAYLAND_DISPLAY=*|XAUTHORITY=*|XDG_SESSION_TYPE=*|XDG_CURRENT_DESKTOP=*|LANG=*|LC_*=*|DBUS_SESSION_BUS_ADDRESS=*|XDG_RUNTIME_DIR=*|XDG_CONFIG_HOME=*|XDG_DATA_HOME=*|XDG_DATA_DIRS=*)
                session+=("$kv")
                if [[ "$kv" == XDG_RUNTIME_DIR=* ]]; then runtime=${kv#*=}; fi
                ;;
        esac
    done < "/proc/$pid/environ" || return 1
    [[ "$runtime" == /* ]] || return 1
    if [[ -S "$runtime/wayland-0" && " ${session[*]}" != *" WAYLAND_DISPLAY="* ]]; then
        session+=("WAYLAND_DISPLAY=wayland-0")
    fi
    for kv in "${session[@]}"; do options+=("--setenv=$kv"); done
    as_user+=(env -i "HOME=$home" "USER=$user" "LOGNAME=$user" PATH=/usr/local/bin:/usr/bin:/bin
        "XDG_RUNTIME_DIR=$runtime" "DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus" "${session[@]}")
    command -v "${as_user[0]}" >/dev/null || return 1
    # 等旧实例清理完套接字再启动，避免两个实例互删端点。
    kill "$pid" || return 1
    for ((i=0; i<400; i++)); do
        process_running "$pid" || break
        sleep 0.1
    done
    if process_running "$pid"; then
        echo "Nextalk: Fcitx5 退出超时，请在退出后运行 fcitx5 -d" >&2
        return 1
    fi

    # 桌面环境可能已经自动重新拉起输入法。
    if ! fcitx_running "$uid" &&
        command -v systemd-run >/dev/null && [[ -S "$runtime/bus" ]] &&
        "${as_user[@]}" systemd-run --user --collect --quiet --property=Type=exec \
            "${options[@]}" /usr/bin/fcitx5 </dev/null; then
        if wait_for_plugin "$runtime"; then return 0; fi
    fi
    # 没有用户服务管理器，或新实例启动后立即退出。不要重复启动仍在运行的实例。
    if ! fcitx_running "$uid"; then
        "${as_user[@]}" fcitx5 -d </dev/null || return 1
    fi
    wait_for_plugin "$runtime"
}

main() {
    local pid uid user
    for pid in $(pgrep -x fcitx5); do
        uid=$(ps -o uid= -p "$pid" | tr -d ' ')
        [[ "$uid" =~ ^[0-9]+$ ]] || continue
        user=$(id -nu "$uid") || continue
        if restart_session "$pid" "$uid" "$user"; then
            echo "Nextalk: Fcitx5 插件已就绪 ($user) / Fcitx5 plugin ready"
        else
            echo "Nextalk: 无法确认 Fcitx5 插件已就绪 ($user)，请检查输入法 / Check Fcitx5 and the Nextalk addon" >&2
        fi
    done
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main; fi
