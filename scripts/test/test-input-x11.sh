#!/bin/bash
# 依赖 Xvfb、xdotool、xclip、xmodmap 和系统 Python 的 GTK3 绑定。
set -euo pipefail
cd "$(dirname "$0")/../../voice_capsule"
if [[ ${1:-} != --isolated ]]; then
    dir=$(mktemp -d)
    trap 'rm -rf "$dir"; flutter build linux --debug --no-pub' EXIT
    flutter build linux --debug --target tool/input_smoke.dart --no-pub
    touch "$dir/nt-isolated"
    env -u WAYLAND_DISPLAY XDG_RUNTIME_DIR="$dir" XDG_SESSION_TYPE=x11 \
        GDK_BACKEND=x11 NO_AT_BRIDGE=1 GTK_USE_PORTAL=0 GSETTINGS_BACKEND=memory \
        timeout 30 xvfb-run -a dbus-run-session -- bash ../scripts/test/test-input-x11.sh --isolated
    exit
fi
[[ -f "$XDG_RUNTIME_DIR/nt-isolated" && "$XDG_SESSION_TYPE" == x11 && -z "${WAYLAND_DISPLAY:-}" ]]
export NEXTALK_XVFB="$DISPLAY"
bundle=build/linux/x64/debug/bundle
helper="$bundle/lib/nextalk-input"
work="$XDG_RUNTIME_DIR"
cat >"$work/nt-entry.py" <<'PY'
import gi
gi.require_version('Gtk', '3.0')
from gi.repository import Gtk
window = Gtk.Window(title='nt-entry')
entry = Gtk.Entry()
window.add(entry)
entry.connect('activate', lambda e: (print(e.get_text()), Gtk.main_quit()))
window.show_all()
Gtk.main()
PY
/usr/bin/python3 "$work/nt-entry.py" >"$work/text" &
entry=$!
id=$(xdotool search --sync --onlyvisible --name nt-entry | tail -1)
xdotool windowfocus "$id"
focus=$("$helper" focus)
[[ $focus == *:Nt-entry.py ]]
xmodmap -pke > "$work/before"
printf '你好，Nextalk！😀' | "$helper" unicode "$focus"
xmodmap -pke | diff "$work/before" -
printf '原文' | xclip -selection clipboard
"$bundle/voice_capsule"
xdotool key Return
wait "$entry"
[[ $(cat "$work/text") == '你好，Nextalk！😀粘贴😀' ]]
if "$helper" paste "$focus"; then exit 1; fi
echo 'X11 输入、焦点保护和剪贴板恢复通过'

# 终端只运行 read，不将输入内容解释为命令。使用新总线和临时运行目录。
if [[ -x /usr/libexec/gnome-terminal-server ]] && command -v gnome-terminal >/dev/null; then
    /usr/libexec/gnome-terminal-server &
    server=$!
    gdbus wait --session --timeout 5 org.gnome.Terminal
    gnome-terminal --title nt-terminal -- bash --noprofile --norc -c \
        'IFS= read -r line; printf "%s" "$line" >"$XDG_RUNTIME_DIR/terminal-result"'
    id=$(xdotool search --sync --onlyvisible --name nt-terminal | tail -1)
    xdotool windowfocus "$id"
    terminal=$("$helper" focus)
    [[ $terminal == *:Gnome-terminal ]]
    printf '你好，终端 😀' | xclip -selection clipboard
    "$helper" terminal "$terminal"
    xdotool key Return
    for i in {1..100}; do
        [[ -s "$work/terminal-result" ]] && break
        sleep .02
    done
    [[ $(cat "$work/terminal-result") == '你好，终端 😀' ]]
    kill "$server" 2>/dev/null || true
    echo 'GNOME Terminal 粘贴通过'
fi
