#!/usr/bin/env python3
"""多个显示服务同时有焦点时，验证插件把文字交给用户正在用的窗口。

私有总线中运行嵌套 GNOME 和真实 Fcitx5，屏蔽系统总线，不操作用户桌面。
用法：focus_target.py <含 libnextalk.so 的目录>
"""

import os
import re
import struct
import subprocess as sp
import sys
import time
from pathlib import Path

from fcitx_box import Box, require, run_boxed, wait

ENTRY = """
import gi, sys
gi.require_version('Gtk', '3.0')
from gi.repository import Gtk
w = Gtk.Window(title=sys.argv[1]); e = Gtk.Entry(); w.add(e)
e.connect('changed', lambda e: open(sys.argv[1], 'w').write(e.get_text()))
w.set_default_size(300, 80); w.show_all(); w.present(); Gtk.main()
"""


def inside(addon):
    box = Box()
    home, start, focused, text = box.home, box.start, box.focused, box.text

    def entry(name, **env):
        return start(sys.executable, "-c", ENTRY, name, **env)

    def send(value):
        data = value.encode()
        with box.connect() as client:
            client.sendall(struct.pack("<I", len(data)) + data)
            ack = client.recv(1)[0]
        time.sleep(0.4)
        return ack

    failures = []

    def expect(step, value, receiver):
        ack = send(value)
        got = [n for n in ("native", "xwayland", "hidden") if value in text(n)]
        ok = ack == 3 and got == [receiver]
        print(f"{'通过' if ok else '失败'} {step}：回复 {ack}，收到者 {got}，焦点 {focused()}",
              flush=True)
        if not ok:
            failures.append(step)

    try:
        box.xvfb(197)
        box.xvfb(198)
        start("gnome-shell", "--nested", "--wayland", "--wayland-display=nt-wayland",
              DISPLAY=":197", XDG_SESSION_TYPE="wayland", XWAYLAND_NO_GLAMOR="1",
              MUTTER_DEBUG_DUMMY_MODE_SPECS="900x600")
        wait((home / "nt-wayland").exists, "嵌套 GNOME", 25)
        inner = wait(lambda: re.search(r"public X11 display (:\d+)",
                                       text("gnome-shell.log")), "XWayland")[1]
        auth = wait(lambda: next(home.glob(".mutter-Xwaylandauth.*"), None), "XWayland 授权")
        # 首次启动停在概览界面，先退出才会把键盘焦点交给窗口。
        x197 = {**os.environ, "DISPLAY": ":197"}
        shell = wait(lambda: re.search(
            r'(0x[0-9a-f]+) "gnome-shell":.*?\s[0-9]{3,}x[0-9]{3,}',
            sp.run(["xwininfo", "-root", "-tree"], env=x197, capture_output=True,
                   text=True).stdout), "GNOME 窗口")[1]
        time.sleep(1)
        sp.run(["xdotool", "windowfocus", shell], env=x197, timeout=5)
        time.sleep(2)
        sp.run(["xdotool", "key", "Escape"], env=x197, timeout=5)
        session = dict(WAYLAND_DISPLAY="nt-wayland", DISPLAY=inner, XAUTHORITY=str(auth),
                       XDG_SESSION_TYPE="wayland", XDG_CURRENT_DESKTOP="GNOME")
        box.fcitx5(addon, **session)
        time.sleep(2)

        entry("native", GDK_BACKEND="wayland", GTK_IM_MODULE=None, **session)
        wait(lambda: ("", "ibus") in focused(), "Wayland 窗口获焦")
        expect("只有 Wayland 窗口", "甲", "native")

        hidden = entry("hidden", GDK_BACKEND="x11", GTK_IM_MODULE="fcitx", DISPLAY=":198")
        time.sleep(1)
        sp.run(["xdotool", "search", "--sync", "--name", "^hidden$", "windowfocus"],
               env={**os.environ, "DISPLAY": ":198"}, timeout=10)
        wait(lambda: len(focused()) == 2, "隐藏窗口同时获焦")
        expect("隐藏程序后获得焦点", "乙", "native")
        hidden.kill()
        hidden.wait()
        wait(lambda: len(focused()) == 1, "隐藏窗口退出")

        entry("xwayland", GDK_BACKEND="x11", GTK_IM_MODULE="fcitx", **session)
        wait(lambda: any(f == "dbus" for _, f in focused()), "XWayland 窗口获焦")
        time.sleep(0.5)
        expect("切换到 XWayland 窗口", "丙", "xwayland")
    finally:
        box.close()
    return bool(failures)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--inside":
        return inside(sys.argv[2])
    require("bwrap", "gnome-shell", "Xvfb", "fcitx5", "xdotool", "gdbus")
    return run_boxed(Path(__file__).resolve(), Path(sys.argv[1]).resolve())


if __name__ == "__main__":
    sys.exit(main())
