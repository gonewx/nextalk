#!/usr/bin/env python3
"""用真实 Fcitx5 和 GTK 窗口核对插件“记住目标、目标没变才提交”的规则。

在私有总线和 Xvfb 中运行，不需要 GNOME，不操作用户桌面。
用法：target_protocol.py <含 libnextalk.so 的目录>
"""

import os
import signal
import struct
import subprocess as sp
import sys
import time
from pathlib import Path

from fcitx_box import Box, require, run_boxed, wait

DISPLAY = ":197"
# 标准输入每行一个命令：first、second 切换输入框，rebuild 销毁并重建第一个输入框。
WINDOW = """
import gi, sys
gi.require_version('Gtk', '3.0')
from gi.repository import GLib, Gtk
name = sys.argv[1]
GLib.set_prgname('nt-' + name)
window = Gtk.Window(title=name)
box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL)
window.add(box)
def entry():
    e = Gtk.Entry()
    e.connect('changed', lambda e: open(name, 'a').write(e.get_text() + '\\n'))
    box.add(e)
    e.show()
    return e
entries = [entry(), entry()]
def command(channel, condition):
    line = channel.readline().strip()
    if line == 'second':
        entries[1].grab_focus()
    elif line == 'first':
        entries[0].grab_focus()
    elif line == 'rebuild':
        entries[0].destroy()
        entries[0] = entry()
        entries[0].grab_focus()
    return bool(line)
GLib.io_add_watch(sys.stdin, GLib.IO_IN | GLib.IO_HUP, command)
window.set_default_size(300, 120)
window.show_all()
entries[0].grab_focus()
Gtk.main()
"""

REMEMBERED, NO_FOCUS_TO_REMEMBER = 0x10, 0x11
NO_FOCUS, COMMITTED, CHANGED = 2, 3, 4
LIMIT = 1024 * 1024


def plain(text):
    data = text.encode()
    return struct.pack("<I", len(data)) + data


def frame(opcode, payload=b""):
    return struct.pack("<IB", 0x80000000 | (1 + len(payload)), opcode) + payload


REMEMBER = frame(1)


def checked(text):
    return frame(2, text.encode())


def inside(addon):
    box = Box()
    failures = []
    count = 0
    windows = {}

    def x(*args):
        sp.run(["xdotool", *args], env={**os.environ, "DISPLAY": DISPLAY}, check=True,
               timeout=10, stdout=sp.DEVNULL)

    def program():
        contexts = box.contexts()
        return contexts[0][1] if len(contexts) == 1 else None

    def context():
        contexts = box.contexts()
        return contexts[0][0] if len(contexts) == 1 else None

    def focus(name):
        x("search", "--sync", "--name", f"^{name}$", "windowfocus")
        wait(lambda: program() == f"nt-{name}", f"窗口 {name} 获焦")

    def open_window(name):
        windows[name] = box.start(
            sys.executable, "-c", WINDOW, name, stdin=sp.PIPE,
            DISPLAY=DISPLAY, GDK_BACKEND="x11", GTK_IM_MODULE="fcitx")
        focus(name)

    def tell(name, command):
        """切换输入框，等新的输入上下文获得焦点。"""
        before = context()
        windows[name].stdin.write(command.encode() + b"\n")
        windows[name].stdin.flush()
        wait(lambda: context() not in (None, before), f"{name} {command}")

    def leave():
        root = sp.check_output(["xwininfo", "-root"], env={**os.environ, "DISPLAY": DISPLAY},
                               text=True).split("Window id: ")[1].split()[0]
        x("windowfocus", root)
        wait(lambda: not box.contexts(), "全部失去焦点")

    def ask(client, data):
        """返回一个字节的回复，连接被断开时返回 None。"""
        try:
            client.sendall(data)
            reply = client.recv(1)
        except ConnectionError:
            return None
        return reply[0] if reply else None

    def expect(step, replies, wanted, text="", receiver=None):
        time.sleep(0.4)
        got = [name for name in ("a", "b") if text and text in box.text(name)]
        # 每段文字最多出现一次，重复提交也算失败。
        times = sum(line.count(text) for name in got for line in box.text(name).splitlines()[-1:])
        ok = replies == wanted and got == ([receiver] if receiver else []) and times == len(got)
        print(f"{'通过' if ok else '失败'} {step}：回复 {replies}，应为 {wanted}，"
              f"收到者 {got}，应为 {receiver}", flush=True)
        if not ok:
            failures.append(step)

    def case(step, before, action, message, wanted, receiver=None):
        """before 为录音开始时的焦点，None 为没有焦点。返回仍连着的客户端。"""
        nonlocal count
        count += 1
        text = f"第{count}句"
        focus(before) if before else leave()
        with box.connect() as client:
            remembered = ask(client, REMEMBER)
            action()
            expect(step, [remembered, ask(client, message(text))],
                   [REMEMBERED if before else NO_FOCUS_TO_REMEMBER, wanted], text, receiver)

    def stay():
        pass

    try:
        box.xvfb(DISPLAY[1:])
        box.fcitx5(addon, DISPLAY=DISPLAY, WAYLAND_DISPLAY=None)
        time.sleep(1)
        open_window("b")
        open_window("a")

        # 旧格式和没有记录时，行为与以前一致。
        with box.connect() as client:
            expect("旧格式", [ask(client, plain("旧格式"))], [COMMITTED], "旧格式", "a")
            expect("从未记录", [ask(client, checked("从未记录"))], [COMMITTED], "从未记录", "a")

        case("没有变化", "a", stay, checked, COMMITTED, "a")
        case("切到 B 再切回 A", "a", lambda: (focus("b"), focus("a")), checked, COMMITTED, "a")
        case("切到 B", "a", lambda: focus("b"), checked, CHANGED)
        case("切到同窗口的另一个输入框", "a", lambda: tell("a", "second"), checked, CHANGED)
        tell("a", "first")
        case("重建输入框", "a", lambda: tell("a", "rebuild"), checked, COMMITTED, "a")
        case("录音开始时没有焦点", None, lambda: focus("a"), checked, COMMITTED, "a")
        case("全部失去焦点", "a", leave, checked, NO_FOCUS)
        case("目标变了但用旧格式", "a", lambda: focus("b"), plain, COMMITTED, "b")

        focus("a")
        with box.connect() as client:
            first = ask(client, REMEMBER)
            focus("b")
            replies = [first, ask(client, REMEMBER), ask(client, checked("覆盖记录"))]
            expect("再次记录覆盖上一次", replies, [REMEMBERED, REMEMBERED, COMMITTED],
                   "覆盖记录", "b")

        focus("a")
        with box.connect() as client:
            first = ask(client, REMEMBER)
            leave()
            second = ask(client, REMEMBER)
            focus("b")
            expect("没有焦点时记录也覆盖上一次", [first, second, ask(client, checked("清空记录"))],
                   [REMEMBERED, NO_FOCUS_TO_REMEMBER, COMMITTED], "清空记录", "b")

        focus("a")
        with box.connect() as client:
            first = ask(client, REMEMBER)
            focus("b")
            expect("目标变了不影响下一次记录",
                   [first, ask(client, checked("丢弃")), ask(client, REMEMBER),
                    ask(client, checked("再次记录"))],
                   [REMEMBERED, CHANGED, REMEMBERED, COMMITTED], "再次记录", "b")
            expect("被拒绝的文字没有出现", [], [], "丢弃")

        focus("a")
        with box.connect() as client:
            first = ask(client, REMEMBER)
        focus("b")
        with box.connect() as client:
            expect("断线清除记录", [first, ask(client, checked("断线"))],
                   [REMEMBERED, COMMITTED], "断线", "b")

        # 帧分段到达：长度、操作码和文本都逐字节发送。
        focus("a")
        with box.connect() as client:
            for step, data, text, wanted in [
                ("逐字节记录", REMEMBER, "", REMEMBERED),
                ("逐字节提交", checked("分段"), "分段", COMMITTED),
                ("逐字节旧格式", plain("旧分段"), "旧分段", COMMITTED),
            ]:
                for i in range(len(data) - 1):
                    client.sendall(data[i:i + 1])
                    time.sleep(0.005)
                expect(step, [ask(client, data[-1:])], [wanted], text, "a" if text else None)

        # 连续发出的请求按顺序逐个回复，不会合并或错位。
        with box.connect() as client:
            replies = [ask(client, REMEMBER + checked("连续甲") + checked("连续乙")),
                       ask(client, b""), ask(client, b"")]
            expect("连续请求", replies, [REMEMBERED, COMMITTED, COMMITTED], "连续乙", "a")

        for step, data in [
            ("未知操作码", frame(0x7F, "非法".encode())),
            ("记录请求带多余内容", frame(1, "非法".encode())),
            ("空的扩展帧", struct.pack("<I", 0x80000000)),
            ("没有文本", frame(2)),
            ("文本超过 1 MB", struct.pack("<IB", 0x80000000 | (LIMIT + 2), 2) + "非法".encode()),
            ("旧格式超过 1 MB", struct.pack("<I", LIMIT + 1) + "非法".encode()),
            # 应用不会发出非法 UTF-8，但它会让 Fcitx5 或目标程序崩溃。
            ("无效的 UTF-8", frame(2, "非法".encode() + b"\xff\xfe")),
            ("旧格式、截断的 UTF-8", struct.pack("<I", 8) + "非法".encode() + b"\xe4\xbd"),
        ]:
            with box.connect() as client:
                expect(f"{step}：断开", [ask(client, data)], [None], "非法")
            with box.connect() as client:
                again = f"{step}之后"
                expect(f"{step}：新连接可用", [ask(client, checked(again))], [COMMITTED], again, "a")

        # 上限不含操作码。没有焦点时只检查是否被接受，不真的输入。
        leave()
        with box.connect() as client:
            expect("旧格式、没有焦点", [ask(client, plain("无处可去"))], [NO_FOCUS], "无处可去")
        with box.connect() as client:
            expect("文本正好 1 MB", [ask(client, frame(2, b"x" * LIMIT))], [NO_FOCUS])

        # Fcitx5 卡住，应用等到超时并断开：恢复后不能再补交，否则重试会输入两次。
        focus("a")
        fcitx = next(p for p in box.procs if p.args[0] == "fcitx5")
        for step, message in [("扩展帧", checked("迟到")), ("旧格式", plain("迟到"))]:
            fcitx.send_signal(signal.SIGSTOP)
            with box.connect() as client:
                client.sendall(message)
                time.sleep(0.3)
            fcitx.send_signal(signal.SIGCONT)
            with box.connect() as client:
                expect(f"{step}：断开后不补交", [ask(client, REMEMBER)], [REMEMBERED], "迟到")

        # 放在最后：A 退出后不再打开。
        def quit_a():
            windows["a"].kill()
            windows["a"].wait()
            focus("b")

        case("A 退出后 B 获焦", "a", quit_a, checked, CHANGED)
        log = box.text("fcitx5.log")
        ok = "Input target changed" in log and "nt-" not in log
        print(f"{'通过' if ok else '失败'} 日志记录了目标改变，且没有程序名", flush=True)
        if not ok:
            failures.append("日志")
    finally:
        box.close()
    return bool(failures)


def main():
    if len(sys.argv) == 3 and sys.argv[1] == "--inside":
        return inside(sys.argv[2])
    require("bwrap", "Xvfb", "fcitx5", "xdotool", "xwininfo", "gdbus")
    return run_boxed(Path(__file__).resolve(), Path(sys.argv[1]).resolve())


if __name__ == "__main__":
    sys.exit(main())
