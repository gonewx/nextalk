#!/bin/bash
# Fcitx5 的停止、启动和恢复只在这里实现。
#   无参数     安装、升级后以 root 运行：重启正在运行的 Fcitx5，并恢复上次失败的会话
#   --removed  卸载后以 root 运行：重启但不等待插件
#   --ensure   应用以当前用户运行：本该运行却没有运行时启动。0 已就绪，1 失败，3 不需要处理
#   --check    同上，但只判断不启动。0 应恢复，3 不需要
# --ensure 在标准输出打印一个状态词：listening 本来就在监听，started 已启动并就绪，
# not-ready 已启动但插件未就绪，failed 无法启动，not-needed 不需要处理。
# 已有的 Fcitx5 进程不接管，其他输入法的会话不处理，仍在退出的 Fcitx5 不强制结束。
# 同一用户有多个 Fcitx5 时一个都不停止，只提示手动重启。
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
# 重启本机的 fcitx5 时为 1：同时运行的 Flatpak 版属于另一个会话，不算作已经启动。
native_only=0

# 旧插件可能还要等客户端 recv 超时，以 0.1 秒为单位。
EXIT_WAIT=${NEXTALK_EXIT_WAIT:-400}

# 以用户身份运行一条命令的上限，以秒为单位。
RUN_LIMIT=${NEXTALK_RUN_LIMIT:-30}

# 以目标用户身份执行。root 不直接操作用户目录中的文件，以免被符号链接引到别处。
# 会话变量由用户控制，目标为 root 时一律拒绝，不把它们用于 root 身份的命令。
# setsid 使命令脱离安装者的终端，用户的程序无法向 root 的终端注入输入。
# 用户能让自己的服务和进程一直不响应，因此由 root 限时，不能让安装一直等下去。
run_as() {
    local uid=$1 user=$2
    shift 2
    if [[ "$uid" == 0 ]]; then
        return 1
    elif [[ "$uid" == "$EUID" ]]; then
        "$@"
        return
    fi
    if command -v runuser >/dev/null; then
        timeout -k 5 "$RUN_LIMIT" setsid -w runuser -u "$user" -- "$@"
    else
        timeout -k 5 "$RUN_LIMIT" setsid -w sudo -u "$user" -- "$@"
    fi
}

# run_as 能否切换到该用户。必须在停掉 fcitx5 之前确认。
can_run_as() {
    if [[ "$1" == "$EUID" ]]; then return 0; fi
    if { command -v runuser || command -v sudo; } >/dev/null &&
        setsid -w true 2>/dev/null </dev/null; then return 0; fi
    echo "Nextalk: 未重启 uid $1 的 Fcitx5，缺少 runuser（或 sudo）或 setsid，请手动重启 / Did not restart Fcitx5 of uid $1, runuser (or sudo) or setsid is missing, restart it manually" >&2
    return 1
}

# 进程名可以伪造：用户能用名为 fcitx5 的链接运行 setuid 程序，得到有效 uid 为 0、环境却由
# 自己控制的进程。只有四个 uid 一致且不是 root 时才输出 uid，否则不碰该进程。
# setuid 程序还能把四个 uid 都换成另一个普通用户，此时环境仍由原来的调用者控制，但进程不可
# 转储，environ 归 root 所有，因此以 root 运行时再核对它的属主。带文件能力的 fcitx5 也会被跳过。
# 不核对 /proc/PID/exe，包装脚本和升级后被替换的程序都对不上。
environ_owned() {
    [[ $(stat -c %u "/proc/$1/environ" 2>/dev/null) == "$2" ]]
}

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
    if ((EUID == 0)) && ! environ_owned "$1" "$real"; then
        # 核对期间退出的进程不提示。
        [[ ! -e "/proc/$1/environ" ]] ||
            echo "Nextalk: 已跳过无法确认环境来源的 Fcitx5 (PID $1)，请手动重启 / Skipped Fcitx5 whose environment cannot be trusted, restart it manually" >&2
        return 1
    fi
    echo "$real"
}

# 以 root 运行时，会话声称的运行时目录必须归该用户所有。
runtime_owned() {
    ((EUID != 0)) || [[ $(stat -L -c %u -- "$2" 2>/dev/null) == "$1" ]] && return 0
    echo "Nextalk: 跳过 uid $1 的 Fcitx5，运行时目录不存在或不属于该用户 / Skipped Fcitx5 of uid $1, its runtime directory is missing or not owned by that user" >&2
    return 1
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

# 进程是否在其他 PID 命名空间，例如宿主机上看到的容器内 fcitx5。读不到时不当成不同。
foreign_process() {
    local mine theirs
    mine=$(readlink /proc/self/ns/pid 2>/dev/null)
    theirs=$(readlink "/proc/$1/ns/pid" 2>/dev/null)
    [[ -n "$mine" && -n "$theirs" && "$mine" != "$theirs" ]]
}

# Flatpak 从 1.8 起把应用放在 app-flatpak-<应用>-<编号>.scope 中。它也有自己的 PID 命名空间，
# 但属于用户的桌面，不是容器。读不到 cgroup 时不算。
flatpak_process() {
    [[ "$(cat "/proc/$1/cgroup" 2>/dev/null)" == */app-flatpak-* ]]
}

# 无法检查进程时按“在运行”处理，宁可不启动。
fcitx_running() {
    local other pids code=0
    pids=$(pgrep -u "$1" -x fcitx5) || code=$?
    ((code <= 1)) || return 0
    for other in $pids; do
        process_running "$other" || continue
        if flatpak_process "$other"; then
            ((native_only)) || return 0
        elif ! foreign_process "$other"; then
            return 0
        fi
    done
    return 1
}

# 该用户是否有多个本机 fcitx5，不含容器和 Flatpak 版。无法检查进程时按有多个处理。
several_running() {
    local other pids count=0 code=0
    pids=$(pgrep -u "$1" -x fcitx5) || code=$?
    ((code <= 1)) || return 0
    for other in $pids; do
        if ! process_running "$other" || foreign_process "$other" || flatpak_process "$other"; then continue; fi
        ((++count))
    done
    ((count > 1))
}

# 上次停止的旧进程可能正在退出，fcitx5 -d 和 -r 启动时也会短暂出现两个。最多等 5 秒，
# 之后仍有多个才算。
several_sessions() {
    local i
    for ((i=0; i<50 && i<EXIT_WAIT; i++)); do
        several_running "$1" || return 1
        sleep 0.1
    done
    several_running "$1"
}

# 新实例启动后的确认。
wait_for_start() {
    local i
    if ((removing)); then
        # 多看一会儿，新进程可能启动后很快退出。
        for i in 1 2 3 4 5; do
            sleep 0.3
            fcitx_running "$1" || return 1
        done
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

# 以给定的会话环境启动 fcitx5 并确认就绪。返回 1 无法启动，2 已启动但插件未就绪。
launch_session() {
    local uid=$1 user=$2 home runtime kv binary=$FCITX5
    shift 2
    local -a session=("$@") options=() clean=()
    home=$(getent passwd "$uid" | cut -d: -f6)
    [[ -n "$home" ]] || return 1
    runtime=$(session_runtime "$uid" "${session[@]}")
    [[ "$runtime" == /* ]] && runtime_owned "$uid" "$runtime" || return 1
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
    wait_for_start "$uid" "$runtime" && return 0
    fcitx_running "$uid" && return 2
    return 1
}

# save_pending <uid> <用户> <运行时目录> <会话变量…>。写不进去不影响重启。
# 独占创建，删除旧文件后又被植入链接时放弃写入。
save_pending() {
    local uid=$1 user=$2 file="$3/$PENDING_NAME"
    shift 3
    printf '%s\0' "$@" | run_as "$uid" "$user" \
        timeout 5 sh -c 'umask 077; rm -f -- "$1" && set -C && cat >"$1"' sh "$file" >/dev/null 2>&1 || true
}

# 限制时间和大小，避免用户放置的特殊文件卡住安装。
load_pending() {
    read_session < <(run_as "$1" "$2" timeout 5 head -c 65536 -- "$3" </dev/null 2>/dev/null)
}

drop_pending() {
    run_as "$1" "$2" rm -f -- "$3" </dev/null >/dev/null 2>&1 || true
}

# Fcitx5 是否由 KWin 作为“虚拟键盘”启动。KWin 只给自己启动的进程输入权限，连接从
# WAYLAND_SOCKET 传入，停掉后另起的拿不到，整个输入法都会失效。
# 调用前已核对过进程属主；这个变量由用户控制，但只会让脚本不去停止它。
started_by_kwin() {
    grep -zq '^WAYLAND_SOCKET=' "/proc/$1/environ" 2>/dev/null
}

# 返回 1 无法确认就绪，2 已说明原因，3 停掉后没能重新启动。
restart_session() {
    local pid=$1 uid=$2 user=$3 native_only=1 runtime i code=0
    [[ -r /proc/$pid/environ ]] || return 1
    if started_by_kwin "$pid"; then
        echo "Nextalk: 没有重启 Fcitx5 ($user)，它由 KDE 的“虚拟键盘”启动，重启会让输入法失效。请重新登录，使插件变化生效 / Did not restart Fcitx5, it was started by the KDE virtual keyboard setting and would stop working, log in again to apply the plugin change" >&2
        return 2
    fi
    local -a session=()
    read_session < "/proc/$pid/environ" || return 1
    runtime=$(session_runtime "$uid" "${session[@]}")
    [[ "$runtime" == /* ]] || return 1
    if [[ -S "$runtime/wayland-0" && " ${session[*]}" != *" WAYLAND_DISPLAY="* ]]; then
        session+=("WAYLAND_DISPLAY=wayland-0")
    fi
    getent passwd "$uid" >/dev/null || return 1
    # 必须在停掉原进程之前确认，否则停掉后无法启动。
    runtime_owned "$uid" "$runtime" && can_run_as "$uid" || return 2
    # 卸载后没有程序会再读标记。
    if ((!removing)); then save_pending "$uid" "$user" "$runtime" "${session[@]}"; fi
    # 等旧实例清理完套接字再启动，避免两个实例互删端点。
    # 读取环境期间编号可能已换成别的进程，停止前再确认一次。
    if [[ "$(trusted_uid "$pid")" != "$uid" ]] || ! kill "$pid"; then
        drop_pending "$uid" "$user" "$runtime/$PENDING_NAME"
        return 1
    fi
    for ((i=0; i<EXIT_WAIT; i++)); do
        process_running "$pid" || break
        sleep 0.1
    done
    if process_running "$pid"; then
        echo "Nextalk: Fcitx5 退出超时，请在它退出后运行 fcitx5 -d 或重新登录 / Fcitx5 is still exiting, once it has exited run fcitx5 -d or log in again" >&2
        return 2
    fi
    launch_session "$uid" "$user" "${session[@]}" || code=$?
    case $code in
        0) ;;
        1) return 3 ;;
        *) return $((removing ? 3 : 1)) ;;
    esac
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
        # 不含 uid 0：root 会话的 Fcitx5 不处理。
        [[ "$uid" =~ ^[1-9][0-9]*$ ]] && user=$(id -nu "$uid" 2>/dev/null) || continue
        runtime_owned "$uid" "$runtime" && can_run_as "$uid" || continue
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
    local pid uid user pids code several=' '
    # 先处理以往留下的标记，再重启本次运行前已有的实例。本次超时留下的标记
    # 要留给下次：旧进程此刻仍在，立即检查会误以为不需要恢复。
    pids=$(pgrep -x fcitx5) || true
    resume_pending
    for pid in $pids; do
        # 无法在 Flatpak 沙箱内重新启动，因此也不停止。
        if foreign_process "$pid" || flatpak_process "$pid"; then continue; fi
        uid=$(trusted_uid "$pid") || continue
        user=$(id -nu "$uid") || continue
        # 停掉一个后，另一个仍在运行，无法确认停掉的那个是否已重新启动。
        if [[ "$several" == *" $uid "* ]]; then continue; fi
        if several_running "$uid"; then
            if several_sessions "$uid"; then
                several+="$uid "
                echo "Nextalk: $user 有多个 Fcitx5 正在运行，没有停止它们，请在各个会话中手动重启 Fcitx5 或重新登录 / $user has several Fcitx5 instances running, none was stopped, restart Fcitx5 manually in each session or log in again" >&2
                continue
            fi
            # 等待期间退出的旧进程不需要处理。
            process_running "$pid" || continue
        fi
        code=0
        restart_session "$pid" "$uid" "$user" || code=$?
        case "$removing$code" in
            ?2) ;;
            00) echo "Nextalk: Fcitx5 插件已就绪 ($user) / Fcitx5 plugin ready" ;;
            # 卸载时没有停止原进程，旧插件可能仍在其中。
            11) echo "Nextalk: 未重启 Fcitx5 ($user)，如仍在运行请手动重启或重新登录 / Did not restart Fcitx5, if it is still running restart it or log in again" >&2 ;;
            10) echo "Nextalk: 已重启 Fcitx5 ($user) / Fcitx5 restarted" ;;
            01) echo "Nextalk: 无法确认 Fcitx5 插件已就绪 ($user)，请检查输入法 / Check Fcitx5 and the Nextalk addon" >&2 ;;
            *) echo "Nextalk: Fcitx5 未能重新启动 ($user)，请以该用户运行 fcitx5 -d 或重新登录 / Fcitx5 did not restart, as that user run fcitx5 -d or log in again" >&2 ;;
        esac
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

# 判断本用户的 fcitx5 是否该启动。返回 0 应启动，3 不需要。动作为 --ensure 时删除过期标记。
should_start() {
    local action=$1 uid=$2 user=$3 file=$4
    local -a session=()
    if fcitx_running "$uid" || [[ ! -x "$FCITX5" || ! -f "$ADDON_CONF" ]]; then return 3; fi
    case "$(session_input_method)" in
        fcitx) return 0 ;;
        # 保留标记：这些变量可能是 GNOME 填入的，下次安装仍可能需要恢复。
        other) return 3 ;;
    esac
    [[ -f "$file" ]] || return 3
    load_pending "$uid" "$user" "$file"
    display_alive "$(session_runtime "$uid" "${session[@]}")" "${session[@]}" && return 0
    if [[ "$action" == --ensure ]]; then drop_pending "$uid" "$user" "$file"; fi
    return 3
}

# 以当前用户运行。root 会话不处理。
ensure_session() {
    local action=$1 uid=$EUID user runtime file code=0
    local -a session=()
    runtime=${XDG_RUNTIME_DIR:-}
    [[ "$runtime" == /* ]] || runtime="$RUNTIME_ROOT/$uid"
    file="$runtime/$PENDING_NAME"
    # 这里不删除标记：正在退出的旧插件也可能仍显示为在监听。
    if [[ "$action" == --ensure ]] && plugin_ready "$runtime"; then
        echo listening
        return 0
    fi
    if ((uid == 0)) || plugin_ready "$runtime" || ! user=$(id -nu) ||
        ! should_start "$action" "$uid" "$user" "$file"; then
        if [[ "$action" == --ensure ]]; then echo not-needed; fi
        return 3
    fi
    [[ "$action" == --ensure ]] || return 0
    read_session < "/proc/$$/environ"
    launch_session "$uid" "$user" "${session[@]}" || code=$?
    case $code in
        0)
            drop_pending "$uid" "$user" "$file"
            echo started
            ;;
        2) echo not-ready; return 1 ;;
        *) echo failed; return 1 ;;
    esac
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
