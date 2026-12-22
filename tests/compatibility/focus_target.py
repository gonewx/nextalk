#!/usr/bin/env python3
"""多个显示服务同时有焦点时，验证插件把文字交给用户正在用的窗口。

私有总线中运行嵌套 GNOME 和真实 Fcitx5，屏蔽系统总线，不操作用户桌面。
用法：focus_target.py <含 libnextalk.so 的目录>
"""

import os
import re
import shutil
import socket
import struct
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve()
ROOT = HERE.parents[2]
BUS = """<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen>
<policy context="default"><allow send_destination="*" eavesdrop="true"/>
<allow eavesdrop="true"/><allow own="*"/></policy></busconfig>"""
ENTRY = """
import gi, sys
gi.require_version('Gtk', '3.0')
from gi.repository import Gtk
w = Gtk.Window(title=sys.argv[1]); e = Gtk.Entry(); w.add(e)
e.connect('changed', lambda e: open(sys.argv[1], 'w').write(e.get_text()))
w.set_default_size(300, 80); w.show_all(); w.present(); Gtk.main()
"""


def wait(check, what, seconds=12):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(0.05)
    raise SystemExit(f"超时：{what}")


def inside(addon):
    home = Path.cwd()
    procs = []
    # GNOME Shell 需要能连上系统总线，用同一条私有总线顶替。
    os.environ["DBUS_SYSTEM_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]

    def start(*cmd, **env):
        full = {k: v for k, v in {**os.environ, **env}.items() if v is not None}
        log = open(home / (Path(cmd[0]).name + ".log"), "ab")
        procs.append(sp.Popen(cmd, env=full, stdout=log, stderr=log))
        return procs[-1]

    def xvfb(number):
        start("Xvfb", f":{number}", "-screen", "0", "1000x700x24", "-nolisten", "tcp")
        wait(Path(f"/tmp/.X11-unix/X{number}").exists, "Xvfb")

    def focused():
        out = sp.run(
            ["gdbus", "call", "--session", "--dest", "org.fcitx.Fcitx5",
             "--object-path", "/controller", "--method",
             "org.fcitx.Fcitx.Controller1.DebugInfo"],
            capture_output=True, text=True).stdout
        return re.findall(r"program:(\S*) frontend:(\S+) \S+ focus:1", out)

    def entry(name, **env):
        return start(sys.executable, "-c", ENTRY, name, **env)

    def text(name):
        path = home / name
        return path.read_text() if path.exists() else ""

    def send(value):
        client = socket.socket(socket.AF_UNIX)
        client.settimeout(3)
        client.connect(str(home / "nextalk-fcitx5.sock"))
        data = value.encode()
        client.sendall(struct.pack("<I", len(data)) + data)
        ack = client.recv(1)[0]
        client.close()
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
        xvfb(197)
        xvfb(198)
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
        lib = sp.check_output(["pkg-config", "--variable=libdir", "Fcitx5Core"], text=True).strip()
        session = dict(WAYLAND_DISPLAY="nt-wayland", DISPLAY=inner, XAUTHORITY=str(auth),
                       XDG_SESSION_TYPE="wayland", XDG_CURRENT_DESKTOP="GNOME")
        start("fcitx5", FCITX_ADDON_DIRS=f"{addon}:{lib}/fcitx5", **session)
        wait((home / "nextalk-fcitx5.sock").is_socket, "插件")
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
        for proc in reversed(procs):
            proc.kill()
        for proc in procs:
            proc.wait()
    return bool(failures)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--inside":
        return inside(sys.argv[2])
    addon = Path(sys.argv[1]).resolve()
    if not (addon / "libnextalk.so").is_file():
        raise SystemExit("目录中没有 libnextalk.so")
    missing = [c for c in ("bwrap", "gnome-shell", "Xvfb", "fcitx5", "xdotool", "gdbus")
               if not shutil.which(c)]
    if missing:
        raise SystemExit("缺少 " + "、".join(missing))
    with tempfile.TemporaryDirectory(prefix="nt-focus-") as work:
        home = Path(work)
        (home / "bus.conf").write_text(BUS)
        conf = home / ".local/share/fcitx5/addon"
        conf.mkdir(parents=True)
        source = next(p for p in (addon / "nextalk.conf", ROOT / "addons/fcitx5/src/nextalk.conf",
                                  Path("/usr/share/fcitx5/addon/nextalk.conf")) if p.exists())
        shutil.copy(source, conf / "nextalk.conf")
        env = dict(PATH="/usr/bin:/bin", HOME=work, XDG_RUNTIME_DIR=work, LANG="C.UTF-8",
                   GSETTINGS_BACKEND="memory", NO_AT_BRIDGE="1")
        # 独立的 /tmp 和进程空间：显示编号不与桌面冲突，退出时不留进程。
        cmd = ["bwrap", "--dev-bind", "/", "/", "--tmpfs", "/tmp", "--tmpfs", "/run/dbus",
               "--dir", "/tmp/.X11-unix", "--bind", work, work,
               "--ro-bind", str(ROOT), str(ROOT), "--ro-bind", str(addon), str(addon),
               "--unshare-pid", "--proc", "/proc", "--die-with-parent", "--chdir", work]
        if os.path.exists("/usr/bin/ibus-daemon"):
            cmd += ["--ro-bind", "/bin/false", "/usr/bin/ibus-daemon"]
        cmd += ["dbus-run-session", f"--config-file={work}/bus.conf", "--",
                sys.executable, str(HERE), "--inside", str(addon)]
        code = sp.run(cmd, env=env, stdin=sp.DEVNULL, timeout=90).returncode
        if code:
            for log in ("gnome-shell.log", "fcitx5.log"):
                path = home / log
                if path.exists():
                    print(f"--- {log}\n" + "\n".join(path.read_text(errors="replace").splitlines()[:45]))
        return code


if __name__ == "__main__":
    sys.exit(main())
