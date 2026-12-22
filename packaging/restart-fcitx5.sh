#!/bin/bash
# 安装和升级共用。只重启原先运行 Fcitx5 的用户，保留其他输入法会话。
# 在用户服务中以前台模式运行，避免安装结束后守护进程跟着安装器退出。

# 停掉 fcitx5 前记下会话环境，确认新实例就绪后删除。上次停掉却没能拉起时，
# 下次安装据此补起，不必猜测会话是否使用 fcitx5。放在 /run 下，重启即清空。
PENDING_DIR=${NEXTALK_PENDING_DIR:-/run/nextalk/fcitx5-pending}

# 运行时目录是登录时挂载的 tmpfs，全部注销时卸载。tmpfs 根的 inode 恒为 1，
# 用创建时间（即挂载时间）区分登录周期；不支持时退回用户服务管理器的启动时间。
runtime_id() {
    local birth pid
    birth=$(stat -c %W "$1" 2>/dev/null)
    if [[ "$birth" =~ ^[1-9][0-9]*$ ]]; then
        echo "b$birth"
        return
    fi
    pid=$(pgrep -o -u "$(stat -c %u "$1" 2>/dev/null)" -x systemd 2>/dev/null) &&
        [[ -r /proc/$pid/stat ]] && awk '{print "s" $22}' "/proc/$pid/stat"
}

# 旧插件可能还要等客户端 recv 超时，以 0.1 秒为单位。
EXIT_WAIT=${NEXTALK_EXIT_WAIT:-400}

# 进程名可以伪造。只有四个 uid 一致且不是 root 时才输出 uid，否则不碰该进程。
trusted_uid() {
    local key='' real='' effective='' saved='' fs=''
    while read -r key real effective saved fs; do
        [ "$key" = Uid: ] && break
    done 2>/dev/null <"/proc/$1/status"
    # 读不到时进程通常已退出，不提示。
    [ "$key" = Uid: ] && [ -n "$fs" ] || return 1
    if [ "$real" = 0 ] || [ "$real" != "$effective" ] ||
        [ "$real" != "$saved" ] || [ "$real" != "$fs" ]; then
        echo "Nextalk: 已跳过以 root 或混合身份运行的 Fcitx5 (PID $1)，请手动重启 / Skipped Fcitx5 running as root or with mixed user IDs, restart it manually" >&2
        return 1
    fi
    echo "$real"
}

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

# 以 session 数组中的会话环境启动 fcitx5 并等待插件就绪。
launch_session() {
    local uid=$1 user=$2 home runtime="/run/user/$1" kv
    shift 2
    local -a session=("$@") options=() as_user=(runuser -u "$user" --)
    home=$(getent passwd "$uid" | cut -d: -f6)
    [[ -n "$home" ]] || return 1
    for kv in "${session[@]}"; do
        if [[ "$kv" == XDG_RUNTIME_DIR=* ]]; then runtime=${kv#*=}; fi
    done
    [[ "$runtime" == /* ]] || return 1
    if ! command -v runuser >/dev/null; then
        as_user=(sudo -u "$user" --)
    fi
    for kv in "${session[@]}"; do options+=("--setenv=$kv"); done
    as_user+=(env -i "HOME=$home" "USER=$user" "LOGNAME=$user" PATH=/usr/local/bin:/usr/bin:/bin
        "XDG_RUNTIME_DIR=$runtime" "DBUS_SESSION_BUS_ADDRESS=unix:path=$runtime/bus" "${session[@]}")
    command -v "${as_user[0]}" >/dev/null && command -v setsid >/dev/null || return 1
    # 用户的程序不能接触管理员的终端：脱离控制终端，下面的输出也不接到终端。
    as_user=(setsid -w "${as_user[@]}")

    # 桌面环境可能已经自动重新拉起输入法。
    if ! fcitx_running "$uid" &&
        command -v systemd-run >/dev/null && [[ -S "$runtime/bus" ]] &&
        "${as_user[@]}" systemd-run --user --collect --quiet --property=Type=exec \
            "${options[@]}" /usr/bin/fcitx5 </dev/null >/dev/null 2>&1; then
        if wait_for_plugin "$runtime"; then return 0; fi
    fi
    # 没有用户服务管理器，或新实例启动后立即退出。不要重复启动仍在运行的实例。
    if ! fcitx_running "$uid"; then
        "${as_user[@]}" fcitx5 -d </dev/null >/dev/null 2>&1 || return 1
    fi
    wait_for_plugin "$runtime"
}

# 标记格式：第一项为运行时目录 inode，其余为 NUL 分隔的会话环境。
save_pending() {
    local uid=$1 runtime=$2
    shift 2
    mkdir -p "$PENDING_DIR" && chmod 700 "$PENDING_DIR" || return 0
    printf '%s\0' "$(runtime_id "$runtime")" "$@" >"$PENDING_DIR/$uid" || true
}

restart_session() {
    local pid=$1 uid=$2 user=$3 runtime="/run/user/$2" kv i
    [[ -r /proc/$pid/environ ]] || return 1
    local -a session=()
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
    getent passwd "$uid" >/dev/null || return 1
    # 没有 setsid 就无法安全启动，不要先停掉还能用的实例。
    command -v setsid >/dev/null || return 1
    save_pending "$uid" "$runtime" "${session[@]}"
    # 等旧实例清理完套接字再启动，避免两个实例互删端点。
    # 读取环境期间编号可能已换成别的进程，停止前再确认一次。
    if [[ "$(trusted_uid "$pid")" != "$uid" ]] || ! kill "$pid"; then
        rm -f "$PENDING_DIR/$uid"
        return 1
    fi
    for ((i=0; i<EXIT_WAIT; i++)); do
        process_running "$pid" || break
        sleep 0.1
    done
    if process_running "$pid"; then
        echo "Nextalk: Fcitx5 退出超时，请在退出后运行 fcitx5 -d" >&2
        return 1
    fi
    launch_session "$uid" "$user" "${session[@]}" || return 1
    rm -f "$PENDING_DIR/$uid"
}

# 上次安装停掉了 fcitx5 却没能拉起：同一登录周期内仍无 fcitx5 时按原环境补起。
resume_pending() {
    local file uid user stamp runtime kv
    for file in "$PENDING_DIR"/*; do
        [[ -f "$file" ]] || continue
        uid=${file##*/}
        local -a fields=() session=()
        # root 的标记只会来自旧版脚本，其中的环境不可信。
        if ! [[ "$uid" =~ ^[1-9][0-9]*$ ]] || ! user=$(id -nu "$uid" 2>/dev/null) ||
            fcitx_running "$uid"; then
            rm -f "$file"
            continue
        fi
        while IFS= read -r -d '' kv; do fields+=("$kv"); done <"$file"
        stamp=${fields[0]:-}
        session=("${fields[@]:1}")
        runtime="/run/user/$uid"
        for kv in "${session[@]}"; do
            if [[ "$kv" == XDG_RUNTIME_DIR=* ]]; then runtime=${kv#*=}; fi
        done
        # 用户已注销或重新登录：新会话由桌面自行启动输入法，不再干预。
        if [[ -z "$stamp" || "$(runtime_id "$runtime")" != "$stamp" ]]; then
            rm -f "$file"
            continue
        fi
        if launch_session "$uid" "$user" "${session[@]}"; then
            rm -f "$file"
            echo "Nextalk: 已恢复上次未能重启的 Fcitx5 ($user) / Restored Fcitx5"
        else
            echo "Nextalk: 无法恢复 Fcitx5 ($user)，请运行 fcitx5 -d 或重新登录 / Run fcitx5 -d or log in again" >&2
        fi
    done
}

main() {
    local pid uid user pids
    # 先处理以往留下的标记，再重启本次运行前已有的实例。本次超时留下的标记
    # 要留给下次：旧进程此刻仍在，立即检查会误以为不需要恢复。
    pids=$(pgrep -x fcitx5) || true
    resume_pending
    for pid in $pids; do
        uid=$(trusted_uid "$pid") || continue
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
