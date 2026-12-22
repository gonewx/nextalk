"""安装包也可使用的本地自检。所有按键、窗口和剪贴板仅存在于新的 Xvfb 中。"""

import json
import os
import shlex
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path


def check(ok, message):
    if not ok:
        raise RuntimeError(message)


def wait(probe, seconds=5, reason="等待超时"):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = probe()
        if value:
            return value
        time.sleep(0.035)
    raise TimeoutError(reason)


def isolated(command, timeout, extra=None, log=None, visible=False):
    """不用调用者的 HOME、显示服务、输入法、无障碍总线或会话服务。"""
    with tempfile.TemporaryDirectory(prefix="nt-display-") as root:
        env = {
            "PATH": "/usr/local/bin:/usr/bin:/bin",
            "LANG": "C.UTF-8",
            "HOME": root,
            "XDG_RUNTIME_DIR": root,
            "TMPDIR": root,
            "XDG_SESSION_TYPE": "x11",
            "GDK_BACKEND": "x11",
            "GTK_USE_PORTAL": "0",
            "GIO_USE_VFS": "local",
            "GSETTINGS_BACKEND": "memory",
            "LIBGL_ALWAYS_SOFTWARE": "1",
            "NO_AT_BRIDGE": "1",
            "GTK_IM_MODULE": "simple",
        }
        env.update(extra or {})
        Path(root, "isolated").touch(mode=0o600)
        screen = "-screen 0 1280x800x24"
        if visible:
            # xvfb-run 管理独立的显示号和 cookie。只有嵌套服务器连接外层显示。
            check(
                shutil.which("Xephyr") and os.getenv("DISPLAY"),
                "交互授权需要 Xephyr 和外层 X11 显示",
            )
            display = shlex.quote(os.environ["DISPLAY"])
            auth = shlex.quote(
                os.environ.get("XAUTHORITY", str(Path.home() / ".Xauthority"))
            )
            wrapper = Path(root, "Xvfb")
            wrapper.write_text(
                f'#!/bin/sh\nexec env DISPLAY={display} XAUTHORITY={auth} /usr/bin/Xephyr "$@"\n'
            )
            wrapper.chmod(0o700)
            env["PATH"] = root + ":" + env["PATH"]
            screen = "-screen 1280x800"
        process = sp.Popen(
            [
                "xvfb-run",
                "-a",
                "-s",
                screen + " -nolisten tcp",
                "dbus-run-session",
                "--",
                *command,
            ],
            env=env,
            cwd=root,
            start_new_session=True,
            stdin=sp.DEVNULL,
            stdout=log,
            stderr=log,
        )
        try:
            return process.wait(timeout)
        finally:
            # 超时或应用崩溃时，清理本次测试的整个进程组。
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(process.pid, sig)
                except ProcessLookupError:
                    break
                time.sleep(0.15)
            process.wait()
            # Electron 和浏览器可能创建新进程组，在专属临时目录销毁前等待关闭。
            time.sleep(0.6)


def guard():
    root = Path.cwd()
    check(
        root == Path.home() == Path(os.environ["XDG_RUNTIME_DIR"])
        and root.name.startswith("nt-display-")
        and (root / "isolated").is_file()
        and os.environ["DISPLAY"].startswith(":")
        and "DBUS_SESSION_BUS_ADDRESS" in os.environ,
        "需要隔离的显示会话",
    )
    (root / "isolated").write_text(os.environ["DISPLAY"])


def run(*args, data=None, timeout=5):
    return sp.run(
        args, input=data, stdout=sp.PIPE, check=True, timeout=timeout
    ).stdout.decode("utf8")


def window(title):
    def find():
        p = sp.run(
            ["xdotool", "search", "--onlyvisible", "--name", title],
            check=False,
            stdout=sp.PIPE,
            timeout=2,
        )
        ids = p.stdout.splitlines()
        return ids[-1].decode() if ids else None

    wid = wait(find, 15, "找不到测试窗口")
    run("xdotool", "windowfocus", "--sync", wid)
    wait(lambda: run("xdotool", "getwindowfocus").strip() == wid, reason="窗口没有焦点")
    return wid


def receiver(kind, name, program="nt-receiver"):
    # 不通过剪贴板读取测试结果，避免污染恢复测试。
    def save(value):
        tmp = Path(name + ".tmp")
        tmp.write_bytes(value.encode("utf8"))
        tmp.replace(name)

    if kind.startswith("qt"):
        if kind == "qt5":
            from PyQt5.QtWidgets import QApplication, QPlainTextEdit
        else:
            from PyQt6.QtWidgets import QApplication, QPlainTextEdit
        app = QApplication([name])
        edit = QPlainTextEdit()
        edit.setWindowTitle(name)
        edit.textChanged.connect(lambda: save(edit.toPlainText()))
        edit.show()
        edit.setFocus()
        app.exec()
    else:
        import gi

        gi.require_version("Gtk", kind[-1] + ".0")
        from gi.repository import GLib, Gtk

        GLib.set_prgname(program)
        win = Gtk.Window(title=name)
        edit = Gtk.TextView()
        edit.set_wrap_mode(Gtk.WrapMode.CHAR)
        buf = edit.get_buffer()
        buf.connect("changed", lambda b: save(b.get_text(*b.get_bounds(), True)))
        win.set_default_size(460, 260)
        if kind == "gtk4":
            win.set_child(edit)
        else:
            win.add(edit)
            edit.show()
        win.present()
        edit.grab_focus()
        GLib.MainLoop().run()


def smoke(helper):
    guard()
    text = "语音 Nextalk 😀"
    entry = sp.Popen([sys.executable, __file__, "gtk3", "nt-check"])
    try:
        window("^nt-check$")
        focus = run(helper, "focus")
        before = run("xmodmap", "-pke")
        run(helper, "unicode", focus, data=text.encode())
        check(run("xmodmap", "-pke") == before, "键盘映射有变化")
        sp.run(
            ["xclip", "-selection", "clipboard", "-in"],
            input="粘贴".encode(),
            stdout=sp.DEVNULL,
            check=True,
        )
        run(helper, "paste", focus)
        wait(
            lambda: (
                Path("nt-check").exists()
                and Path("nt-check").read_text() == text + "粘贴"
            ),
            reason="内容不一致",
        )
    finally:
        entry.terminate()
        entry.wait(3)


def self_test(helper):
    required = [
        "xvfb-run",
        "Xvfb",
        "xauth",
        "dbus-run-session",
        "xdotool",
        "xclip",
        "xmodmap",
    ]
    missing = [name for name in required if not shutil.which(name)]
    try:
        import gi

        gi.require_version("Gtk", "3.0")
    except (ImportError, ValueError):
        missing.append("python3-gi / GTK 3")
    if not os.access(helper, os.X_OK):
        missing.append("nextalk-input")
    if missing:
        return {"status": "skipped", "missing": missing}
    try:
        code = isolated(
            [sys.executable, str(Path(__file__).resolve()), "smoke", helper],
            25,
            log=sp.DEVNULL,
        )
        return {"status": "passed" if code == 0 else "failed"}
    except (OSError, sp.TimeoutExpired):
        return {"status": "failed"}


if __name__ == "__main__":
    if sys.argv[1] == "smoke":
        smoke(sys.argv[2])
    elif sys.argv[1] in ("gtk3", "gtk4", "qt5", "qt6"):
        receiver(*sys.argv[1:])
    else:
        print(json.dumps(self_test(sys.argv[1])))
