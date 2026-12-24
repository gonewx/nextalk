"""隔离桌面兼容性测试。缺少可选程序时明确跳过，已运行但结果错误时失败。"""

import argparse
import ast
import contextlib
import http.server
import json
import math
import os
import platform
import re
import secrets
import select
import shutil
import signal
import socket
import struct
import subprocess as sp
import sys
import threading
import time
from pathlib import Path

from self_test import check, guard, isolated, run, wait, window

HERE = Path(__file__).resolve().parent
BUILD = HERE.parents[1] / "build/compat"
PY = "/usr/bin/python3"
TEXT = "你好，Nextalk 123 😀 Ω! @#$%^&*()"
SUITES = (
    "x11",
    "apps",
    "fcitx5",
    "gnome",
    "kwin",
    "kwin-firefox",
    "sway",
    "sway-paste",
)

# 从文本框复制两行文字，参数 2 为 1 时带粗体
COPY_SOURCE = r"""
import sys
kind, styled = sys.argv[1], sys.argv[2] == "1"
text = "普通文字 <b>&\n第二行"
if kind == "gtk3":
    import gi
    gi.require_version("Gdk", "3.0")
    gi.require_version("Gtk", "3.0")
    from gi.repository import Gdk, GLib, Gtk
    win = Gtk.Window(title="nt-source")
    view = Gtk.TextView()
    buf = view.get_buffer()
    buf.set_text(text)
    if styled:
        buf.apply_tag(buf.create_tag("b", weight=700), buf.get_start_iter(), buf.get_iter_at_offset(3))
    win.add(view)
    win.show_all()
    def copy():
        buf.select_range(*buf.get_bounds())
        buf.copy_clipboard(Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD))
        print("copied", flush=True)
    GLib.timeout_add(300, copy)
    Gtk.main()
else:
    from importlib import import_module
    W = import_module(f"PyQt{kind[-1]}.QtWidgets")
    C = import_module(f"PyQt{kind[-1]}.QtCore")
    app = W.QApplication(["nt-source"])
    edit = W.QTextEdit("<p>普通<b>粗体</b></p>") if styled else W.QPlainTextEdit(text)
    edit.show()
    def copy():
        edit.selectAll()
        edit.copy()
        print("copied", flush=True)
    C.QTimer.singleShot(300, copy)
    app.exec()
"""


def capture():
    screenshot = os.environ.get("NT_FAILURE_FRAME")
    if screenshot and not Path(screenshot).exists() and shutil.which("import"):
        with contextlib.suppress(Exception):
            run("import", "-window", "root", screenshot)


def start(*args, **kwargs):
    return sp.Popen(args, start_new_session=True, **kwargs)


@contextlib.contextmanager
def child(*args, **kwargs):
    proc = start(*args, **kwargs)
    try:
        yield proc
    except Exception:
        capture()
        raise
    finally:
        for sig in (signal.SIGTERM, signal.SIGKILL):
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, sig)
            try:
                proc.wait(2)
                break
            except sp.TimeoutExpired:
                continue
        proc.wait()


def available(*commands):
    missing = [s for s in commands if not shutil.which(s)]
    if missing:
        raise Skip("缺少 " + ", ".join(missing))


class Skip(Exception):
    pass


def contents(path):
    return Path(path).read_text() if Path(path).exists() else ""


def clip(text, mime="UTF8_STRING"):
    sp.run(
        ["xclip", "-selection", "clipboard", "-t", mime, "-in"],
        input=text.encode(),
        stdout=sp.DEVNULL,
        timeout=3,
        check=True,
    )


def restored(probe):
    """按键发出约 2 秒后才在后台恢复。"""

    def done():
        # 换回原内容的瞬间剪贴板为空，wl-paste 会报错退出
        with contextlib.suppress(sp.CalledProcessError):
            return probe()

    wait(done, 6, "剪贴板未恢复")


def read_clip(mime="UTF8_STRING"):
    return run("xclip", "-selection", "clipboard", "-t", mime, "-out")


def read_result(proc, timeout):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if select.select([proc.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
            line = proc.stdout.readline()
            check(line, "测试程序提前退出")
            if line.startswith(b"NT "):
                reply = json.loads(line[3:])
                return reply
    raise TimeoutError("等待输入程序回复超时")


@contextlib.contextmanager
def browser_page():
    """仅在回环接口提供一次性测试页，直接从 textarea 取值，避免窗口标题缓存。"""
    path = "/" + secrets.token_hex(16)
    state = {"loaded": False, "ready": False, "value": "", "seq": -1}
    page = b"""<!doctype html><meta charset=utf-8><title>nt-browser</title>
    <textarea autofocus></textarea><script>
    const t = document.querySelector('textarea');
    let seq=0;
    function report() {
      const ready = document.hasFocus() && document.activeElement === t;
      fetch(location.pathname, {method:'POST',body:JSON.stringify({seq:++seq,ready,value:t.value})});
    }
    t.addEventListener('input', report);
    window.addEventListener('blur', report);
    setInterval(() => { if(document.hasFocus()) t.focus(); report(); }, 100);
    </script>"""

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            if self.path != path:
                self.send_error(404)
                return
            state["loaded"] = True
            self.send_response(200)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.end_headers()
            self.wfile.write(page)

        def do_POST(self):
            size = int(self.headers.get("Content-Length", 0))
            if (
                self.path != path
                or not 0 < size <= 4096
                or self.headers.get("Origin") != origin
            ):
                self.send_error(400)
                return
            update = json.loads(self.rfile.read(size))
            if update["seq"] > state["seq"]:
                state.update(update)
            self.send_response(204)
            self.end_headers()

    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        origin = f"http://127.0.0.1:{server.server_port}"
        thread = threading.Thread(
            target=server.serve_forever, args=(0.05,), daemon=True
        )
        thread.start()
        try:
            yield origin + path, state
        finally:
            server.shutdown()
            thread.join()


def failure_reason(ex):
    # 子进程异常的默认字符串含完整命令行，可能带有自定义输入。
    if isinstance(ex, sp.TimeoutExpired):
        return "子进程等待超时"
    if isinstance(ex, sp.CalledProcessError):
        return f"子进程退出 {ex.returncode}"
    if type(ex) is RuntimeError or (type(ex) is TimeoutError and ex.errno is None):
        return str(ex)[:280]
    return type(ex).__name__


class Session:
    def __init__(self, args):
        self.args = args
        self.helper = args.bundle / "lib/nextalk-input"
        self.rows = []
        self.suite = args.worker

    def case(self, name, task):
        row = {"suite": self.suite, "case": name, "status": "passed"}
        self.stage = "setup"
        self.row = row
        self.rows.append(row)
        frame = self.args.out / f"{self.suite}-{name}.png"
        frame.unlink(missing_ok=True)
        if not self.args.text:
            os.environ["NT_FAILURE_FRAME"] = str(frame)
        begin = time.monotonic()
        try:
            task()
        except Skip as ex:
            row.update(status="skipped", reason=str(ex), stage=self.stage)
        except Exception as ex:  # noqa: BLE001 — 隔离失败，保留其余用例的结果
            row.update(status="failed", reason=failure_reason(ex), stage=self.stage)
            capture()
        row["elapsed_ms"] = round(1000 * (time.monotonic() - begin), 2)
        print(
            f"[{row['status'].upper()}] {self.suite}/{name} stage={row.get('stage', 'finish')} trace_id={row.get('trace_id', '-')} elapsed_ms={row['elapsed_ms']}",
            flush=True,
        )
        tmp = self.args.out / (self.suite + ".tmp")
        tmp.write_text(json.dumps(self.rows, ensure_ascii=False))
        tmp.replace(tmp.with_suffix(".json"))

    def command(self, **data):
        self.driver.stdin.write((json.dumps(data) + "\n").encode())
        self.driver.stdin.flush()
        reply = read_result(self.driver, 130 if data.get("op") == "authorize" else 12)
        if "trace_id" in reply and self.stage == "submit":
            for key in ("trace_id", "steps", "diagnostic", "backend", "outcome"):
                if key in reply:
                    self.row[key] = reply[key]
        check("error" not in reply, "输入服务异常 " + reply.get("error", ""))
        return reply

    def cpu_ms(self):
        fields = (
            Path(f"/proc/{self.driver.pid}/stat").read_text().rsplit(")", 1)[1].split()
        )
        return (int(fields[11]) + int(fields[12])) * 1000 / os.sysconf("SC_CLK_TCK")

    def focused_contexts(self, program="nt-receiver"):
        contexts = run(
            "gdbus",
            "call",
            "--session",
            "--dest",
            "org.fcitx.Fcitx5",
            "--object-path",
            "/controller",
            "--method",
            "org.fcitx.Fcitx.Controller1.DebugInfo",
        )
        # 没有能力标志的输入上下文不输出 cap，KWin 下的就是这样。
        return re.findall(
            rf"IC \[(\w+)\] program:{program} frontend:\S+ (?:cap:\S+ )?focus:1",
            contexts,
        )

    def fcitx_focus(self, name):
        """切换到窗口，等 Fcitx5 确认焦点已从别处换到它。"""
        before = self.focused_contexts()
        # 新窗口获焦后，Fcitx5 偶尔一直显示没有焦点，切走再切回来即可。
        for _ in range(3):
            window(f"^{name}$")
            with contextlib.suppress(TimeoutError):
                wait(lambda: self.focused_contexts() not in ([], before), 2)
                return
            root = run("xdotool", "search", "--maxdepth", "0", "--class", ".*").strip()
            run("xdotool", "windowfocus", root)
        raise TimeoutError(f"Fcitx5 未确认 {name} 的焦点")

    def inject(self, text, mode="paste", expected="submitted", **opts):
        self.stage = "focus"
        for key in ("trace_id", "steps", "diagnostic", "backend", "outcome"):
            self.row.pop(key, None)
        if (
            mode == "native"
            and expected == "submitted"
            and self.suite in ("kwin", "kwin-firefox", "fcitx5")
        ):
            # 应用获焦与 Fcitx 建立输入上下文异步发生。只在隔离总线上确认目标。
            program = "firefox" if self.suite == "kwin-firefox" else "nt-receiver"

            wait(
                lambda: self.focused_contexts(program),
                5,
                "Fcitx5 未确认目标输入上下文焦点",
            )
        self.stage = "submit"
        self.row.update(mode=mode, expected=expected)
        before = self.cpu_ms()
        reply = self.command(mode=mode, text=text, **opts)
        self.row["driver_cpu_ms"] = round(
            self.row.get("driver_cpu_ms", 0) + self.cpu_ms() - before, 2
        )
        status = Path(f"/proc/{self.driver.pid}/status").read_text()
        self.row["driver_peak_kib"] = int(re.search(r"VmHWM:\s+(\d+)", status)[1])
        if reply["outcome"] == "submitted":
            self.row.setdefault("samples_ms", []).append(reply["ms"])
        check(reply["outcome"] == expected, f"预期 {expected}，收到 {reply['outcome']}")
        if expected == "submitted":
            wanted = {
                "fcitx5": "fcitx5",
                "sway": "wtype"
                if mode == "auto"
                and len(text) <= 64
                and not any(ch in text for ch in "\t\n\r")
                else "wayland-keyboard",
                "sway-paste": "wayland-keyboard",
                "gnome": "portal" if self.args.portal else "gnome",
                "kwin-firefox": "portal" if self.args.portal else "fcitx5",
                "kwin": "portal" if self.args.portal else "fcitx5",
            }.get(self.suite, "unicode" if mode == "unicode" else "xtest")
            check(reply["backend"] == wanted, f"未经过指定后端 {wanted}")

    def verify(self, actual, expected):
        self.stage = "readback"

        def matches():
            value = actual()
            self.row.update(expected_chars=len(expected), received_chars=len(value))
            return value == expected

        wait(matches, 3, "目标文本与预期不一致")
        time.sleep(0.08)
        check(matches(), "完成后又出现重复或延迟输入")
        self.row["exact"] = True

    @contextlib.contextmanager
    def editor(self, kind="gtk3", name="nt-editor"):
        self.stage = "focus"
        test = (
            f"from PyQt{kind[-1]} import QtWidgets"
            if kind.startswith("qt")
            else (f"import gi; gi.require_version('Gtk','{kind[-1]}.0')")
        )
        if sp.call([PY, "-c", test], stdout=sp.DEVNULL, stderr=sp.DEVNULL):
            if kind == "gtk3":
                raise RuntimeError("缺少 GTK3 Python 绑定")
            raise Skip(f"缺少 {kind} Python 绑定")
        Path(name).unlink(missing_ok=True)
        with child(PY, HERE / "self_test.py", kind, name):
            if self.suite in ("gnome", "kwin", "kwin-firefox", "sway", "sway-paste"):

                def active():
                    result = sp.run(
                        [self.helper, "accessible"],
                        check=False,
                        stdout=sp.PIPE,
                        timeout=3,
                    )
                    return result.returncode == 0 and any(
                        name in result.stdout.lower()
                        for name in [b"self_test", b"nt-receiver"]
                    )

                wait(active, 10, "AT-SPI 未确认测试窗口焦点")
            elif self.suite == "fcitx5":
                self.fcitx_focus(name)
            else:
                window("^" + name + "$")
            yield lambda: contents(name)

    def roundtrip(self, kind, text, mode="paste", repeat=1):
        with self.editor(kind) as actual:
            if self.suite != "fcitx5":
                clip("原有内容")
            for _ in range(repeat):
                self.inject(text, mode)
            self.verify(actual, text * repeat)
            self.stage = "restore"
            self.row["clipboard_restored"] = None
            if self.suite != "fcitx5":
                restored(lambda: read_clip() == "原有内容")
                self.row["clipboard_restored"] = True

    def repeat_native(self, actual):
        for _ in range(self.args.repeat):
            # 应用在录音开始时就记住输入位置，查询不计入上屏耗时。
            self.command(op="capture")
            self.inject("重复", "native", captured=True)
        self.verify(actual, "重复" * self.args.repeat)

    def focus_change(self):
        with self.editor() as first:
            self.command(op="capture")
            with self.editor(name="nt-second") as second:
                self.inject(TEXT, expected="manual", captured=True)
                self.verify(lambda: first() + second(), "")

    def clipboard(self):
        self.stage = "clipboard"
        clip("原有文本")
        check(
            self.command(op="clipboard", action="Begin", text="临时")["ok"], "借用失败"
        )
        try:
            clip("用户新复制")
            wait(lambda: read_clip() == "用户新复制")
        finally:
            self.command(op="clipboard", action="End")
        check(read_clip() == "用户新复制", "覆盖了用户复制的内容")

    def protected(self):
        with self.editor() as actual:
            clip("<b>富文本</b>", "text/html")
            self.inject(TEXT, expected="protectedClipboard")
            self.verify(actual, "")
            check(read_clip("text/html") == "<b>富文本</b>", "富文本损坏")

    def plain_widget(self, kind):
        """纯文本框附带的内部格式不算富文本，带样式的仍然保护。"""
        for styled in (False, True):
            with child(PY, "-c", COPY_SOURCE, kind, str(int(styled)), stdout=sp.PIPE) as source:
                if not source.stdout.readline():
                    raise Skip(f"缺少 {kind} Python 绑定")
                ok = self.command(op="clipboard", action="Begin", text="临时")["ok"]
                self.command(op="clipboard", action="End")
                check(ok != styled, "没有保护富文本" if styled else "纯文本被当成富文本")

    def modifier_held(self):
        with self.editor() as actual:
            clip("原有内容")
            run("xdotool", "keydown", "Super_L")
            try:
                self.inject(TEXT, expected="manual")
            finally:
                run("xdotool", "keyup", "Super_L")
            self.verify(actual, "")
            check(read_clip() == "原有内容", "剪贴板未恢复")

    def unicode(self):
        before = run("xmodmap", "-pke")
        self.roundtrip("gtk3", "中文哈哈哈😀Ωabc", "unicode")
        check(before == run("xmodmap", "-pke"), "键盘映射没有恢复")

    def cancelled(self):
        with self.editor() as actual:
            self.inject(TEXT, expected="cancelled", cancel=True)
            self.verify(actual, "")

    def no_focus(self):
        check(sp.call([self.helper, "focus"]) != 0, "仍有窗口持有焦点")
        self.inject(TEXT, expected="manual")

    def x11(self):
        if self.args.text:
            self.case(
                "custom", lambda: self.roundtrip("gtk3", self.args.text, self.args.mode)
            )
            return
        self.case("no-focus", self.no_focus)
        for kind in ("gtk3", "gtk4", "qt5", "qt6"):
            self.case(kind, lambda kind=kind: self.roundtrip(kind, TEXT))
        self.case("auto", lambda: self.roundtrip("gtk3", TEXT, "auto"))
        self.case("unicode", self.unicode)
        self.case(
            "multiline", lambda: self.roundtrip("gtk3", "第一行\nsecond\n  第三行")
        )
        for length in (1000, 10000):
            self.case(
                f"long-{length}",
                lambda length=length: self.roundtrip("gtk3", "语" * length),
            )
        self.case(
            "repeat", lambda: self.roundtrip("gtk3", "重复", repeat=self.args.repeat)
        )
        self.case("focus-change", self.focus_change)
        self.case("cancelled", self.cancelled)
        self.case("clipboard-takeover", self.clipboard)
        self.case("rich-clipboard", self.protected)
        for kind in ("gtk3", "qt5", "qt6"):
            self.case(f"plain-{kind}", lambda kind=kind: self.plain_widget(kind))
        self.case("modifier-held", self.modifier_held)

    def terminal(self):
        server = "/usr/libexec/gnome-terminal-server"
        available("gnome-terminal", server)
        with child(server):
            run(
                "gdbus",
                "wait",
                "--session",
                "--timeout",
                "5",
                "org.gnome.Terminal",
                timeout=7,
            )
            # 只读原始字节，不启动 shell，也不发送回车。
            run(
                "gnome-terminal",
                "--title=nt-terminal",
                "--",
                PY,
                "-c",
                "import tty,os;tty.setraw(0);f=open('term','wb',buffering=0);"
                "exec('while True: f.write(os.read(0,4096))')",
            )
            window("nt-terminal")
            wait(lambda: Path("term").exists())
            clip("原有内容")
            self.inject("第一行\n第二行", expected="manual")
            self.verify(lambda: contents("term"), "")
            self.inject(TEXT)
            self.verify(lambda: contents("term"), TEXT)

    def browser(self, program):
        self.stage = "focus"
        available(program)
        opts = (
            ["--kiosk", "-no-remote", "-new-instance"]
            if program == "firefox"
            else [
                "--password-store=basic",
                "--user-data-dir=" + str(Path.cwd() / program),
                "--no-first-run",
                "--disable-background-networking",
                "--no-default-browser-check",
                "--disable-sync",
                "--ozone-platform=x11",
            ]
        )
        if program == "firefox":
            prefs = {
                # 仅本轮空白配置关闭首次启动通知，不写入任何条款接受记录。
                "termsofuse.bypassNotification": True,
                "browser.preonboarding.enabled": False,
                "browser.aboutwelcome.enabled": False,
                "browser.startup.homepage_override.mstone": "ignore",
                "browser.shell.checkDefaultBrowser": False,
                "browser.startup.firstrunSkipsHomepage": False,
                "browser.startup.homepage": "about:blank",
                "browser.startup.page": 0,
                # 隔离桌面无硬件加速，浏览器也不需要从桌面 Portal 读取外观。
                "gfx.webrender.software": True,
                "widget.use-xdg-desktop-portal.settings": 0,
                "browser.startup.homepage_override.buildID": "ignore",
                "browser.newtabpage.enabled": False,
                "datareporting.policy.dataSubmissionEnabled": False,
                "browser.startup.preXulSkeletonUI": False,
                "browser.startup.windowsLaunchOnLogin.disableLaunchOnLoginPrompt": True,
            }
            if self.suite == "kwin-firefox":
                # 让原生 Wayland 窗口通过 AT-SPI 提供活动状态。
                prefs["accessibility.force_disabled"] = -1
        env = dict(os.environ, MOZ_AUTOMATION="1")
        native = self.suite == "kwin-firefox"
        if native:
            env.pop("DISPLAY", None)
            env.update(
                MOZ_ENABLE_WAYLAND="1",
                GNOME_ACCESSIBILITY="1",
                MOZ_DISABLE_WAYLAND_PROXY="1",
            )
        with contextlib.ExitStack() as stack:
            for attempt in (1, 2):
                args = opts.copy()
                if program == "firefox":
                    # KWin 下用普通窗口，不让全屏切换阻塞首个页面的加载。
                    if native:
                        args.remove("--kiosk")
                    profile = Path.cwd() / f"firefox-{attempt}"
                    profile.mkdir()
                    (profile / "user.js").write_text(
                        "".join(
                            f'user_pref("{k}",{json.dumps(v)});\n'
                            for k, v in prefs.items()
                        )
                    )
                    args.extend(["-profile", str(profile)])
                url, state = stack.enter_context(browser_page())
                browser = stack.enter_context(child(program, *args, url, env=env))
                if program != "firefox":
                    break
                self.stage = "browser-start"
                self.row.update(
                    browser_starts=attempt, page_loaded=False, page_reported=False
                )
                try:
                    wait(
                        lambda state=state, browser=browser: (
                            state["loaded"] or browser.poll() is not None
                        ),
                        30,
                        "Firefox 未请求测试页",
                    )
                except TimeoutError:
                    self.row.update(
                        profile_opened=(profile / ".parentlock").exists(),
                        prefs_created=(profile / "prefs.js").exists(),
                    )
                    if attempt == 2 or state["loaded"]:
                        raise
                    # 仅重建未请求测试页的浏览器。失焦、提交和读回失败均不重试。
                    stack.close()
                    continue
                check(browser.poll() is None, "Firefox 启动时退出")
                self.row["page_loaded"] = True
                break
            self.stage = "focus"
            if not native:
                wid = window("nt-browser")

            def ready():
                check(browser.poll() is None, "浏览器提前退出")
                return state["ready"]

            try:
                wait(ready, 30, "网页输入框未获焦")
            finally:
                self.row.update(
                    page_loaded=state["loaded"], page_reported=state["seq"] >= 0
                )
            if native:

                def active_firefox():
                    focus = sp.run(
                        [self.helper, "accessible"],
                        capture_output=True,
                        check=False,
                        timeout=3,
                    )
                    return focus.returncode == 0 and b"firefox" in focus.stdout.lower()

                wait(active_firefox, 10, "AT-SPI 未确认 Firefox 活动窗口")
            else:
                clip("原有内容")
                check(run("xdotool", "getwindowfocus").strip() == wid, "浏览器失焦")
            check(ready() and not state["value"], "输入框失焦或已有文字")
            self.row["focus"] = True
            self.inject(TEXT, "native" if native and not self.args.portal else "paste")
            self.verify(lambda: state["value"], TEXT)
            self.stage = "restore"
            if native and self.args.portal:
                restored(
                    lambda: sp.run(
                        ["wl-paste", "--list-types"],
                        capture_output=True,
                        timeout=3,
                        check=False,
                    ).stderr.strip()
                    == b"Nothing is copied"
                )
                self.row["clipboard_restored"] = True
            if not native:
                restored(lambda: read_clip() == "原有内容")

    def electron(self):
        available("code")
        path = Path("sample.txt").resolve()
        path.touch()
        profile = Path.cwd() / "code"
        (profile / "User").mkdir(parents=True)
        (profile / "User/settings.json").write_text(
            json.dumps(
                {
                    "workbench.startupEditor": "none",
                    # 不按 Ctrl+S：粘贴还没处理完时会存下空文件
                    "files.autoSave": "afterDelay",
                    "files.autoSaveDelay": 200,
                    "update.mode": "none",
                    "telemetry.telemetryLevel": "off",
                    "editor.accessibilitySupport": "off",
                    "workbench.tips.enabled": False,
                }
            )
        )
        with child(
            "code",
            "--user-data-dir",
            profile,
            "--extensions-dir",
            profile / "extensions",
            "--disable-extensions",
            "--disable-gpu",
            "--wait",
            "--new-window",
            path,
        ):
            window("sample.txt")
            run("xdotool", "key", "ctrl+1")
            clip("原有内容")
            self.inject(TEXT)
            self.verify(lambda: contents(path), TEXT)

    def apps(self):
        self.case("gnome-terminal", self.terminal)
        for name in (
            "firefox",
            "google-chrome" if shutil.which("google-chrome") else "chromium",
        ):
            self.case(name, lambda name=name: self.browser(name))
        self.case("vscode", self.electron)

    @contextlib.contextmanager
    def input_method(self):
        available("fcitx5", "pkg-config")
        addon = self.args.addon
        if not (addon / "libnextalk.so").exists():
            raise Skip("没有构建 Fcitx5 插件")
        conf = Path(".local/share/fcitx5/addon")
        conf.mkdir(parents=True, exist_ok=True)
        Path("nextalk-fcitx5.sock").unlink(missing_ok=True)
        shutil.copy(addon / "nextalk.conf", conf)
        lib = run("pkg-config", "--variable=libdir", "Fcitx5Core").strip()
        env = dict(os.environ, FCITX_ADDON_DIRS=f"{addon}:{lib}/fcitx5")
        with child(
            "fcitx5",
            "-D",
            "--disable=wayland,waylandim,classicui,notificationitem",
            env=env,
        ):
            wait(lambda: Path("nextalk-fcitx5.sock").is_socket())
            os.environ["GTK_IM_MODULE"] = "fcitx"
            yield

    def fcitx5(self):
        def test():
            with self.input_method():
                with socket.socket(socket.AF_UNIX) as client:
                    client.settimeout(4)
                    client.connect("nextalk-fcitx5.sock")
                    client.sendall(struct.pack("<I", 1) + b"x")
                    queued = client.recv(1) == b"\x01"
                # v0.7.2 的插件只确认已排队，没有焦点时也不报告，只核对能否上屏。
                if not queued:
                    self.inject(TEXT, "native", "manual")
                self.roundtrip("gtk3", self.args.text or TEXT, "native")

        def repeat():
            with self.input_method(), self.editor() as actual:
                self.repeat_native(actual)

        def moved():
            """由应用自己的代码完成记住和提交，两端的格式对不上时这里会失败。"""
            with self.input_method(), self.editor() as first:
                # 直接询问插件，不看应用的结果：应用误退回旧格式时不能当成旧插件跳过。
                with socket.socket(socket.AF_UNIX) as client:
                    client.settimeout(4)
                    client.connect("nextalk-fcitx5.sock")
                    client.sendall(struct.pack("<IB", 0x80000001, 0x01))
                    try:
                        known = client.recv(1) != b""
                    except ConnectionResetError:
                        known = False
                if not known:
                    raise Skip("插件是 v0.9.0 之前的版本，不能记住输入位置")
                origin = self.focused_contexts()
                self.command(op="capture")
                with self.editor(name="nt-second") as second:
                    self.inject(TEXT, "native", expected="moved", captured=True)
                    time.sleep(0.3)
                    self.verify(lambda: first() + second(), "")
                    self.fcitx_focus("nt-editor")
                    check(self.focused_contexts() == origin, "没有回到第一个窗口")
                    self.inject(TEXT, "native", captured=True)
                    self.verify(first, TEXT)
                    self.verify(second, "")

        self.case("commit", test)
        if not self.args.text:
            self.case("moved", moved)
            self.case("repeat", repeat)

    def wayland(self):
        desktop = self.suite.split("-")[0]
        sway_paste = desktop == "sway" and (
            self.suite == "sway-paste" or self.args.mode == "paste"
        )

        def compositor():
            if desktop == "sway":
                Path("config").write_text(
                    "xwayland force\nexec printenv DISPLAY > nested-display\n"
                )
                os.environ.pop("LIBGL_ALWAYS_SOFTWARE", None)
                os.environ.update(
                    XWAYLAND_NO_GLAMOR="1",
                    WLR_BACKENDS="headless",
                    WLR_LIBINPUT_NO_DEVICES="1",
                    WLR_RENDERER="pixman",
                )
                return ["sway", "-c", "config"]
            if desktop == "kwin":
                extra = []
                if self.args.portal:
                    available("Xwayland", "wl-copy", "wl-paste")
                    os.environ.pop("LIBGL_ALWAYS_SOFTWARE", None)
                    os.environ.update(XWAYLAND_NO_GLAMOR="1", LP_NUM_THREADS="2")
                    session = Path("session.sh").absolute()
                    session.write_text(
                        '#!/bin/sh\nprintf "%s\\n%s\\n" "$DISPLAY" "$XAUTHORITY" > nested-display\nexec sleep 240\n'
                    )
                    session.chmod(0o700)
                    extra = ["--xwayland", "--exit-with-session", str(session)]
                return [
                    "kwin_wayland",
                    *extra,
                    "--x11-display",
                    os.environ["DISPLAY"],
                    "--socket",
                    "nt-wl",
                ]
            return [
                "gnome-shell",
                "--wayland",
                "--nested",
                "--no-x11",
                "--sm-disable",
                "--wayland-display=nt-wl",
            ]

        def test(focus_token=False, repeat=False, esc=False):
            cmd = compositor()
            available(cmd[0])
            os.environ.pop("NO_AT_BRIDGE", None)
            os.environ.pop("GDK_BACKEND", None)
            os.environ.update(
                XDG_SESSION_TYPE="wayland",
                XDG_CURRENT_DESKTOP={"kwin": "KDE", "gnome": "GNOME", "sway": "sway"}[
                    desktop
                ],
            )
            if desktop == "gnome" and not self.args.portal:
                os.environ.update(GSETTINGS_BACKEND="keyfile")
                os.environ.pop("GTK_IM_MODULE", None)
                ext = "nextalk@gonewx.com"
                shutil.copytree(
                    HERE.parents[1] / "addons/gnome" / ext,
                    Path(".local/share/gnome-shell/extensions") / ext,
                    dirs_exist_ok=True,
                )
                Path("nt-wl").unlink(missing_ok=True)
                run(
                    "gsettings",
                    "set",
                    "org.gnome.shell",
                    "enabled-extensions",
                    str([ext]),
                )
            local = (
                BUILD / "deps/usr/lib/x86_64-linux-gnu/libexec/xdg-desktop-portal-kde"
            )
            if desktop == "kwin" and self.args.portal and local.is_file():
                # 跟随本地包的解压位置重定位 KDE 自带的桌面入口。
                entry = "org.freedesktop.impl.portal.desktop.kde.desktop"
                source = BUILD / "deps/usr/share/applications" / entry
                dest = Path(".local/share/applications") / entry
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_text(
                    source.read_text().replace(
                        "Exec=/usr/lib/x86_64-linux-gnu/libexec/xdg-desktop-portal-kde",
                        "Exec=" + str(local),
                    )
                )
                os.environ["XDG_CONFIG_DIRS"] = (
                    str(BUILD / "deps/etc/xdg") + ":/etc/xdg"
                )
                run("kbuildsycoca5", "--noincremental", timeout=10)
            with child(*cmd), contextlib.ExitStack() as self.stack:

                def socket():
                    if desktop != "sway":
                        return "nt-wl" if Path("nt-wl").is_socket() else None
                    return next(
                        (p.name for p in Path.cwd().glob("wayland-*") if p.is_socket()),
                        None,
                    )

                os.environ.update(
                    WAYLAND_DISPLAY=wait(socket, 12, "合成器未建立连接"),
                    GDK_BACKEND="wayland",
                )
                if self.args.portal and desktop == "kwin" and local.is_file():
                    # 只在私有总线上加载解压到构建目录的 KDE 后端。
                    self.stack.enter_context(
                        child(
                            local,
                            env=dict(
                                os.environ,
                                QT_QPA_PLATFORM="wayland",
                                QT_LINUX_ACCESSIBILITY_ALWAYS_ON="1",
                            ),
                        )
                    )
                    run(
                        "gdbus",
                        "wait",
                        "--session",
                        "--timeout",
                        "8",
                        "org.freedesktop.impl.portal.desktop.kde",
                        timeout=10,
                    )
                if self.args.portal or self.suite == "kwin-firefox":
                    run(
                        "dbus-update-activation-environment",
                        "WAYLAND_DISPLAY",
                        "XDG_CURRENT_DESKTOP",
                        "XDG_SESSION_TYPE",
                        "GDK_BACKEND",
                    )
                if desktop == "gnome":

                    def shell_window():
                        windows = run("xwininfo", "-root", "-tree")
                        match = re.search(
                            r'(0x[0-9a-f]+) "gnome-shell":.*?\s[0-9]{3,}x[0-9]{3,}',
                            windows,
                        )
                        return match and match[1]

                    wid = wait(shell_window, 10, "未找到 GNOME 嵌套显示窗口")
                    wait(lambda: "IsViewable" in run("xwininfo", "-id", wid), 8)
                    run("xdotool", "windowfocus", wid)
                    time.sleep(2)
                    run("xdotool", "key", "Escape")
                    time.sleep(0.6)
                if desktop == "sway":
                    # 无头合成器初始没有键盘，建立临时虚拟键盘使 seat 获得焦点。
                    available("wtype")
                    if sway_paste:
                        available("wl-copy", "wl-paste")
                    self.stack.enter_context(
                        child("wtype", "-k", "Escape", "-s", "60000")
                    )
                if desktop == "kwin":
                    with (
                        contextlib.nullcontext()
                        if self.args.portal
                        else self.input_method()
                    ):
                        if self.args.portal:
                            display, auth = wait(
                                lambda: contents("nested-display").splitlines(),
                                10,
                                "KWin 未提供独立显示",
                            )
                            check(
                                display != os.environ["DISPLAY"]
                                and re.fullmatch(r":\d+", display),
                                "需要独立 XWayland",
                            )
                            Path("isolated").write_text(display)
                            self.launch(
                                dict(
                                    os.environ,
                                    GDK_BACKEND="x11",
                                    DISPLAY=display,
                                    XAUTHORITY=auth,
                                )
                            )
                        else:
                            self.launch()
                        if self.args.portal:
                            check(
                                not Path("nextalk-fcitx5.sock").exists(),
                                "检测到输入法插件",
                            )
                            self.authorize_portal()
                            self.row.update(
                                plugin=False,
                                keyboard_authorized=True,
                                driver_display="XWayland",
                                target_display="Wayland",
                            )
                        if self.suite == "kwin-firefox":
                            if not self.args.portal:
                                # Xvfb 没有窗口管理器，显式聚焦本轮嵌套合成器。
                                # Firefox 仍只能走 Wayland，网页与 AT-SPI 各自确认焦点。
                                def kwin_window():
                                    match = re.search(
                                        r'(0x[0-9a-f]+) "[^"]*\(nt-wl\)[^"]*":',
                                        run("xwininfo", "-root", "-tree"),
                                    )
                                    return match and match[1]

                                wid = wait(kwin_window, 10, "未找到 KWin 嵌套显示窗口")
                                wait(
                                    lambda: "IsViewable" in run("xwininfo", "-id", wid),
                                    8,
                                )
                                run("xdotool", "windowfocus", wid)
                            self.browser("firefox")
                            return
                        with self.editor() as actual:
                            self.row["focus"] = True
                            text = self.args.text or TEXT
                            if self.args.portal:
                                run(
                                    "wl-copy",
                                    "--type",
                                    "text/plain;charset=utf-8",
                                    data="原有内容".encode(),
                                )
                            self.inject(text, "paste" if self.args.portal else "native")
                            self.verify(actual, text)
                            if self.args.portal:
                                self.stage = "restore"
                                restored(
                                    lambda: run("wl-paste", "--no-newline")
                                    == "原有内容"
                                )
                                self.row["clipboard_restored"] = True
                                self.wayland_clipboard_checks(actual, text)
                    return
                with self.editor() as actual:
                    self.row["focus"] = True
                    if desktop == "sway" and not Path("/usr/bin/wtype").exists():
                        self.row.update(
                            status="partial", reason="已验证焦点，缺少 /usr/bin/wtype"
                        )
                        return
                    if desktop == "sway" and shutil.which("Xwayland"):
                        display = wait(lambda: contents("nested-display").strip(), 4)
                        check(
                            display != os.environ["DISPLAY"]
                            and re.fullmatch(r":\d+", display),
                            "合成器未提供独立的 XWayland 显示",
                        )
                        os.environ.update(DISPLAY=display, GDK_BACKEND="x11,wayland")
                        Path("isolated").write_text(display)
                    self.launch()
                    if desktop != "sway" and self.args.portal:
                        self.authorize_portal()
                    if focus_token:
                        self.focus_token(actual)
                        return
                    if repeat:
                        self.repeat_native(actual)
                        return
                    if esc:
                        self.esc_release()
                        return
                    text = self.args.text or TEXT
                    if sway_paste:
                        run(
                            "wl-copy",
                            "--type",
                            "text/plain;charset=utf-8",
                            data=b"original",
                        )
                        if self.suite == "sway-paste" and not self.args.text:
                            text = TEXT + "\n" + "长文本" * 100
                    mode = (
                        "paste"
                        if self.args.portal or sway_paste
                        else ("auto" if desktop == "sway" else "native")
                    )
                    self.inject(text, mode)
                    self.verify(actual, text)
                    if sway_paste:
                        self.stage = "restore"
                        restored(
                            lambda: run("wl-paste", "--no-newline") == "original"
                        )
                        self.row["clipboard_restored"] = True
                        self.wayland_clipboard_checks(actual, text)

        name = "paste" if sway_paste else "native-window"
        if desktop == "kwin" and not self.args.portal:
            name = "firefox-fcitx5" if self.suite == "kwin-firefox" else "gtk3-fcitx5"
        elif self.args.portal:
            name = (
                "firefox-portal-paste"
                if self.suite == "kwin-firefox"
                else "portal-paste"
            )
        self.case(name, test)
        if desktop == "gnome" and not self.args.portal and not self.args.text:
            self.case("focus-token", lambda: test(focus_token=True))
            self.case("repeat", lambda: test(repeat=True))
            self.case("esc-release", lambda: test(esc=True))

    def focus_token(self, first):
        """GNOME 扩展自行核对窗口：不变才提交，换了窗口就明确拒绝。"""

        def shell(method, *args):
            reply = run(
                "gdbus",
                "call",
                "--session",
                "--dest",
                "org.gnome.Shell",
                "--object-path",
                "/com/gonewx/nextalk/Inject",
                "--method",
                "com.gonewx.nextalk.Inject." + method,
                *args,
            )
            return ast.literal_eval(reply)[0]

        token = shell("GetFocusToken")
        check(token.isdigit(), "没有返回当前窗口的标识")
        self.command(op="capture")
        self.inject(TEXT, "native", captured=True)
        self.verify(first, TEXT)
        with self.editor(name="nt-second") as second:
            wait(
                lambda: shell("GetFocusToken") not in ("", token),
                10,
                "第二个窗口没有焦点",
            )
            result = shell("CommitTextIfFocused", TEXT, token)
            check(result == "ERR: focus changed", "扩展没有拒绝已切换的窗口")
            self.inject(TEXT, "native", expected="moved", captured=True)
            self.verify(lambda: first() + second(), TEXT)
            check(shell("CommitTextIfFocused", TEXT, "") == "OK", "空标识没有提交")
            self.verify(second, TEXT)
            self.verify(first, TEXT)
        wait(lambda: shell("GetFocusToken") == token, 10, "没有回到第一个窗口")
        # 窗口先获得焦点，应用随后才重新启用文字输入。
        time.sleep(0.5)
        self.inject(TEXT, "native", captured=True)
        self.verify(first, TEXT * 2)

        # Wayland 后端的语音窗口一显示就拿走焦点，不能当成输入目标。
        own = "nt-own"
        with child(PY, HERE / "self_test.py", "gtk3", own, "com.gonewx.nextalk"):
            wait(lambda: shell("GetFocusToken") != token, 10, "同名窗口没有焦点")
            time.sleep(0.5)
            check(shell("CommitTextIfFocused", "占位", "") == "OK", "空标识没有提交")
            self.verify(lambda: contents(own), "占位")
            check(shell("GetFocusToken") == "", "把 Nextalk 自己当成了输入目标")
            result = shell("CommitTextIfFocused", TEXT, token)
            check(result == "ERR: no focus", "没有报告缺少输入目标")
            self.inject(TEXT, "native", expected="manual", captured=True)
            self.verify(lambda: first() + contents(own), TEXT * 2 + "占位")
            self.command(op="capture")
        wait(lambda: shell("GetFocusToken") == token, 10, "没有回到第一个窗口")
        time.sleep(0.5)
        self.inject(TEXT, "native", captured=True)
        self.verify(first, TEXT * 3)

    def esc_release(self):
        """抢占 Esc 的程序意外退出后，扩展马上归还，不等 10 分钟的上限。"""
        code = """
import sys, time
import gi
from gi.repository import Gio, GLib
bus = Gio.bus_get_sync(Gio.BusType.SESSION)
proxy = Gio.DBusProxy.new_sync(bus, 0, None, "org.gnome.Shell",
    "/com/gonewx/nextalk/Inject", "com.gonewx.nextalk.Inject", None)
for grab in sys.argv[1].split(","):
    print(proxy.call_sync("GrabCancelKey", GLib.Variant("(b)", (grab == "1",)), 0, 5000, None)[0], flush=True)
time.sleep(60)
"""

        def grab(calls):
            """返回还连着总线的调用方。"""
            caller = self.stack.enter_context(
                child(PY, "-c", code, calls, stdout=sp.PIPE)
            )
            for _ in calls.split(","):
                check(caller.stdout.readline().strip() == b"True", "没有抢占或归还 Esc")
            return caller

        def quit_caller(caller):
            caller.kill()
            caller.wait()
            time.sleep(0.5)

        with open("signals", "wb") as log, child(
            "gdbus",
            "monitor",
            "--session",
            "--dest",
            "org.gnome.Shell",
            "--object-path",
            "/com/gonewx/nextalk/Inject",
            stdout=log,
        ):
            time.sleep(0.5)

            def presses():
                """按一次 Esc，返回扩展截获的次数。"""
                before = contents("signals").count("CancelRequested")
                run("xdotool", "key", "Escape")
                time.sleep(0.6)
                return contents("signals").count("CancelRequested") - before

            check(presses() == 0, "没有录音时 Esc 被截获")
            first = grab("1")
            check(presses() == 1, "录音时没有截获 Esc")
            quit_caller(first)
            check(presses() == 0, "调用方退出后 Esc 仍被占用")

            # 重复抢占和换了调用方时，以最后一个调用方为准。
            old = grab("1,1")
            new = grab("1")
            quit_caller(old)
            check(presses() == 1, "旧调用方退出时误归还了新的抢占")
            quit_caller(new)
            check(presses() == 0, "新调用方退出后 Esc 仍被占用")

            # 正常归还之后退出，不影响下一次。
            quit_caller(grab("1,0"))
            again = grab("1")
            check(presses() == 1, "再次录音时没有截获 Esc")
            quit_caller(again)

    def wayland_clipboard_checks(self, actual, text):
        self.stage = "clipboard"
        # 主用例已成功读回，再验证受保护的剪贴板不会引发第二次提交。
        run("wl-copy", "--type", "text/html", data=b"<b>rich</b>")
        protected = self.command(mode="paste", text=TEXT)
        check(protected["outcome"] == "protectedClipboard", "没有保护富文本")
        check(
            run("wl-paste", "--no-newline", "--type", "text/html") == "<b>rich</b>",
            "富文本被覆盖",
        )
        self.verify(actual, text)
        self.stage = "clipboard"
        self.row["rich_protected"] = True
        run("wl-copy", "--type", "text/plain;charset=utf-8", data=b"old")
        check(
            self.command(op="clipboard", action="Begin", text="temporary")["ok"],
            "无法借用剪贴板",
        )
        try:
            run("wl-copy", "--type", "text/plain;charset=utf-8", data=b"new")
            wait(lambda: run("wl-paste", "--no-newline") == "new")
        finally:
            self.command(op="clipboard", action="End")
        check(run("wl-paste", "--no-newline") == "new", "覆盖了用户中途复制的内容")
        self.row["takeover_preserved"] = True

    def authorize_portal(self):
        self.stage = "authorize"
        try:
            devices = run(
                "gdbus",
                "call",
                "--session",
                "--dest",
                "org.freedesktop.portal.Desktop",
                "--object-path",
                "/org/freedesktop/portal/desktop",
                "--method",
                "org.freedesktop.DBus.Properties.Get",
                "org.freedesktop.portal.RemoteDesktop",
                "AvailableDeviceTypes",
                timeout=10,
            )
        except (sp.CalledProcessError, sp.TimeoutExpired) as ex:
            raise RuntimeError(
                "RemoteDesktop 不可用，检查桌面 Portal 后端及其会话环境"
            ) from ex
        flags = re.search(r"uint32 (\d+)", devices)
        check(flags and int(flags[1]) & 1, "Portal 未提供键盘设备")
        check(self.command(op="authorize")["ok"], "未获得 Portal 授权")

    def launch(self, env=None):
        self.driver = self.stack.enter_context(
            child(
                self.args.bundle / "voice_capsule",
                env=env,
                stdin=sp.PIPE,
                stdout=sp.PIPE,
                bufsize=0,
            )
        )
        check(read_result(self.driver, 18).get("ready"), "启动测试程序失败")

    def execute(self):
        guard()
        with contextlib.ExitStack() as self.stack:
            if self.suite in ("gnome", "kwin", "kwin-firefox", "sway", "sway-paste"):
                self.wayland()
            else:
                self.launch()
                getattr(self, self.suite)()


def summarize(rows):
    samples = sorted(
        t
        for row in rows
        if row["status"] == "passed"
        and row.get("exact")
        and row.get("outcome") == "submitted"
        for t in row.get("samples_ms", [])
    )
    stats = {
        key: sum(r["status"] == key for r in rows)
        for key in ("passed", "failed", "skipped", "partial")
    }
    stats["samples"] = len(samples)
    stats["driver_cpu_ms"] = round(sum(r.get("driver_cpu_ms", 0) for r in rows), 2)
    stats["driver_peak_kib"] = max(
        (r.get("driver_peak_kib", 0) for r in rows), default=0
    )
    if samples:
        for p in (50, 95):
            stats[f"p{p}_ms"] = samples[math.ceil(len(samples) * p / 100) - 1]
    return stats


def report(out, rows, system=None, *, kvm=False):
    stats = summarize(rows)
    data = {
        "system": system or platform.freedesktop_os_release()["PRETTY_NAME"],
        "environment": "QEMU/KVM 虚拟机 · Xvfb"
        if kvm
        else "本机隔离显示 · Xvfb / 嵌套或无头桌面",
        "summary": stats,
        "tests": rows,
    }
    (out / "results.json").write_text(
        json.dumps(data, ensure_ascii=False, indent=2) + "\n"
    )
    labels = {
        "passed": "通过",
        "failed": "失败",
        "skipped": "跳过",
        "partial": "部分验证",
    }
    lines = [
        "# Nextalk 桌面兼容性测试",
        "",
        data["system"] + " · " + data["environment"],
        "",
        "，".join(f"{v} {stats[k]} 项" for k, v in labels.items()),
        "",
        f"提交耗时 P50 为 {stats.get('p50_ms', '—')} ms，P95 为 {stats.get('p95_ms', '—')} ms。仅统计逐字校验通过的 {stats['samples']} 次提交。",
        "",
        f"测试驱动提交期间 CPU 用时 {stats['driver_cpu_ms']} ms，进程峰值内存 {stats['driver_peak_kib']} KiB。",
        "",
        "| 环境 | 用例 | 后端 | 结果 | 说明 |",
        "|---|---|---|---|---|",
    ]
    for r in rows:
        note = r.get("reason", "").replace("|", "/").replace("\n", " ")
        if r["status"] == "failed":
            note += f" · 阶段 {r.get('stage', 'session')} · ID {r.get('trace_id', '—')}"
            if r.get("diagnostic"):
                note += " · " + r["diagnostic"]
        lines.append(
            f"| {r['suite']} | {r['case']} | {r.get('backend', '—')} | {labels[r['status']]} | {note} |"
        )
    (out / "report.md").write_text("\n".join(lines) + "\n")
    print("\n".join(lines), flush=True)
    return int(bool(stats["failed"]) or not (stats["passed"] + stats["partial"]))


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--suite", nargs="+", choices=SUITES, default=list(SUITES))
    p.add_argument("--worker", choices=SUITES, help=argparse.SUPPRESS)
    p.add_argument(
        "--bundle", type=Path, default=BUILD / "app/build/linux/x64/debug/bundle"
    )
    p.add_argument("--addon", type=Path, default=BUILD / "addon")
    p.add_argument("--out", type=Path, default=BUILD / "reports")
    p.add_argument("--repeat", type=int, default=10)
    p.add_argument("--portal", action="store_true")
    p.add_argument(
        "--headless-portal",
        action="store_true",
        help="KDE 隔离桌面运行 Portal 测试，遇到系统确认时不自动放行",
    )
    p.add_argument("--strict", action="store_true")
    p.add_argument(
        "--mode", choices=["auto", "paste", "native", "unicode"], default="auto"
    )
    p.add_argument("--text")
    args = p.parse_args()
    args.out, args.bundle, args.addon = (
        args.out.resolve(),
        args.bundle.resolve(),
        args.addon.resolve(),
    )
    if args.worker:
        Session(args).execute()
        return 0
    if args.headless_portal:
        if not set(args.suite) <= {"kwin", "kwin-firefox"}:
            p.error("--headless-portal 仅用于 kwin 和 kwin-firefox")
        args.portal = True
    if not 1 <= args.repeat <= 1000:
        p.error("重复次数应为 1 到 1000")
    if not (args.bundle / "voice_capsule").is_file():
        p.error("请先运行 make compatibility-build")
    args.out.mkdir(parents=True, exist_ok=True)
    for name in ("report.md", "results.json"):
        (args.out / name).unlink(missing_ok=True)
    rows = []
    for suite in args.suite:
        print(f"运行 {suite}", flush=True)
        path = args.out / (suite + ".json")
        path.unlink(missing_ok=True)
        cmd = [
            PY,
            str(HERE / "run.py"),
            "--worker",
            suite,
            "--bundle",
            str(args.bundle),
            "--addon",
            str(args.addon),
            "--out",
            str(args.out),
            "--repeat",
            str(args.repeat),
        ]
        if args.text:
            cmd.append("--text=" + args.text)
        cmd.extend(["--mode", args.mode])
        if args.portal and suite in ("gnome", "kwin", "kwin-firefox"):
            cmd.append("--portal")
        env = {}
        deps = BUILD / "deps/usr"
        if deps.exists():
            lib = deps / "lib/x86_64-linux-gnu"
            env.update(
                PYTHONPATH=str(deps / "lib/python3/dist-packages"),
                LD_LIBRARY_PATH=str(lib),
                PATH=f"{deps}/bin:/usr/local/bin:/usr/bin:/bin",
            )
            if suite in ("kwin", "kwin-firefox"):
                if (
                    "--portal" in cmd
                    and (deps / "share/xdg-desktop-portal/portals/kde.portal").exists()
                ):
                    env["XDG_DESKTOP_PORTAL_DIR"] = str(
                        deps / "share/xdg-desktop-portal/portals"
                    )
                env.update(
                    QT_PLUGIN_PATH=str(lib / "qt5/plugins"),
                    XDG_DATA_DIRS=f"{deps}/share:/usr/share",
                    QML2_IMPORT_PATH=str(lib / "qt5/qml"),
                )
        try:
            with (args.out / (suite + ".log")).open("wb") as log:
                code = isolated(
                    cmd,
                    180 + args.repeat,
                    env,
                    log,
                    visible="--portal" in cmd and not args.headless_portal,
                )
            check(code == 0 and path.exists(), f"进程退出 {code}，见 {suite}.log")
        except Exception as ex:  # noqa: BLE001 — 隔离失败，保留其余用例的结果
            rows.append(
                {
                    "suite": suite,
                    "case": "session",
                    "status": "failed",
                    "reason": failure_reason(ex),
                    "stage": "session",
                }
            )
        if path.exists():
            rows.extend(json.loads(path.read_text()))
    return report(args.out, rows) or int(
        args.strict and any(r["status"] != "passed" for r in rows)
    )


if __name__ == "__main__":
    sys.exit(main())
