"""私有 Fcitx5 环境：独立的总线、运行时目录、显示和进程空间，不操作用户桌面。"""

import os
import re
import shutil
import socket
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BUS = """<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig><type>session</type><listen>unix:tmpdir=/tmp</listen>
<policy context="default"><allow send_destination="*" eavesdrop="true"/>
<allow eavesdrop="true"/><allow own="*"/></policy></busconfig>"""


def wait(check, what, seconds=12):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = check()
        if value:
            return value
        time.sleep(0.05)
    raise SystemExit(f"超时：{what}")


class Box:
    """在 run_boxed 建立的环境中管理进程，并与插件通信。"""

    def __init__(self):
        self.home = Path.cwd()
        self.procs = []
        # GNOME Shell 需要能连上系统总线，用同一条私有总线顶替。
        os.environ["DBUS_SYSTEM_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]

    def start(self, *cmd, stdin=None, **env):
        full = {k: v for k, v in {**os.environ, **env}.items() if v is not None}
        with open(self.home / (Path(cmd[0]).name + ".log"), "ab") as log:
            self.procs.append(sp.Popen(cmd, env=full, stdin=stdin, stdout=log, stderr=log))
        return self.procs[-1]

    def xvfb(self, number):
        self.start("Xvfb", f":{number}", "-screen", "0", "1000x700x24", "-nolisten", "tcp")
        wait(Path(f"/tmp/.X11-unix/X{number}").exists, "Xvfb")

    def fcitx5(self, addon, **session):
        lib = sp.check_output(["pkg-config", "--variable=libdir", "Fcitx5Core"], text=True).strip()
        self.start("fcitx5", FCITX_ADDON_DIRS=f"{addon}:{lib}/fcitx5", **session)
        wait((self.home / "nextalk-fcitx5.sock").is_socket, "插件")

    def contexts(self):
        """有焦点的输入上下文：(编号, 程序名, 前端)。"""
        out = sp.run(
            ["gdbus", "call", "--session", "--dest", "org.fcitx.Fcitx5",
             "--object-path", "/controller", "--method",
             "org.fcitx.Fcitx.Controller1.DebugInfo"],
            capture_output=True, text=True).stdout
        return re.findall(r"IC \[(\w+)\] program:(\S*) frontend:(\S+) \S+ focus:1", out)

    def focused(self):
        return [(program, frontend) for _, program, frontend in self.contexts()]

    def text(self, name):
        path = self.home / name
        return path.read_text() if path.exists() else ""

    def connect(self):
        client = socket.socket(socket.AF_UNIX)
        client.settimeout(3)
        client.connect(str(self.home / "nextalk-fcitx5.sock"))
        return client

    def close(self):
        for proc in reversed(self.procs):
            proc.kill()
        for proc in self.procs:
            proc.wait()


def run_boxed(script, addon):
    """在隔离环境中以 `<script> --inside <addon>` 重新运行测试脚本，返回退出码。"""
    if not (addon / "libnextalk.so").is_file():
        raise SystemExit("目录中没有 libnextalk.so")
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
                sys.executable, str(script), "--inside", str(addon)]
        code = sp.run(cmd, env=env, stdin=sp.DEVNULL, timeout=90).returncode
        if code:
            for log in ("gnome-shell.log", "fcitx5.log"):
                path = home / log
                if path.exists():
                    print(f"--- {log}\n" + "\n".join(path.read_text(errors="replace").splitlines()[:45]))
        return code


def require(*commands):
    missing = [c for c in commands if not shutil.which(c)]
    if missing:
        raise SystemExit("缺少 " + "、".join(missing))
