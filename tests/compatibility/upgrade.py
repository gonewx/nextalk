"""在私有 Xvfb 和 D-Bus 中验证旧 DEB 插件带连接升级。不会安装软件或重启宿主输入法。"""

import argparse
import os
import shutil
import socket
import struct
import subprocess as sp
import sys
import tempfile
import time
from pathlib import Path

from self_test import check, guard, isolated, wait

ROOT = Path(__file__).resolve().parents[2]
SOCKET = "nextalk-fcitx5.sock"
DISABLE = "--disable=wayland,waylandim,classicui,notificationitem"


def install(library, config):
    for src, dest in [
        (library, Path("libnextalk.so")),
        (config, Path(".local/share/fcitx5/addon/nextalk.conf")),
    ]:
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(src, dest.with_suffix(".tmp"))
        dest.with_suffix(".tmp").replace(dest)


def connect():
    client = socket.socket(socket.AF_UNIX)
    client.settimeout(4)
    client.connect(SOCKET)
    # 只在无目标窗口的隔离会话内等待协议回复，确保服务端已 accept。
    client.sendall(struct.pack("<I", 1) + b"x")
    check(client.recv(1) in (b"\x01", b"\x02"), "插件未确认测试连接")
    return client


def worker(old, new):
    guard()
    install(old / "libnextalk.so", old / "nextalk.conf")
    lib = sp.check_output(
        ["pkg-config", "--variable=libdir", "Fcitx5Core"], text=True
    ).strip()
    os.environ["FCITX_ADDON_DIRS"] = f"{Path.cwd()}:{lib}/fcitx5"
    with sp.Popen(["fcitx5", "-D", DISABLE]) as proc:
        try:
            wait(lambda: Path(SOCKET).is_socket())
            with connect():
                install(new / "libnextalk.so", new / "nextalk.conf")
                # 使用实际退出等待、启动和就绪检查。替换用户切换器，限定到私有会话。
                start = time.monotonic()
                sp.run(
                    [
                        "bash",
                        "-ec",
                        """
                    source "$1"
                    pgrep() { return 1; }
                    setsid() { shift; "$@"; }
                    runuser() {
                        [[ "${*: -2}" == 'fcitx5 -d' ]] || return 1
                        fcitx5 -D "$disable" </dev/null &
                        echo "$!" > new.pid
                    }
                    restart_session "$2" "$(id -u)" "$(id -un)"
                """,
                        "upgrade",
                        ROOT / "packaging/restart-fcitx5.sh",
                        str(proc.pid),
                    ],
                    env=dict(os.environ, disable=DISABLE, NEXTALK_PENDING_DIR="pending"),
                    check=True,
                    timeout=55,
                )
                proc.wait(2)
                print(
                    f"旧插件退出、替换并恢复监听用时 {time.monotonic() - start:.2f} 秒",
                    flush=True,
                )
            with connect() as client:
                # 对端只写入半个消息头，验证新版能中断阻塞的 MSG_WAITALL。
                client.sendall(b"\x05\x00")
                start = time.monotonic()
                os.kill(int(Path("new.pid").read_text()), 15)
                check(not client.recv(1), "新插件退出时连接未关闭")
                wait(lambda: not Path(SOCKET).exists(), 3, "新版插件退出仍在阻塞")
                print(
                    f"新版插件中断连接用时 {time.monotonic() - start:.2f} 秒",
                    flush=True,
                )
        finally:
            if proc.poll() is None:
                proc.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("packages", nargs="+", type=Path)
    parser.add_argument("--addon", type=Path, default=ROOT / "build/compat/addon")
    parser.add_argument("--worker", action="store_true", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.worker:
        worker(args.packages[0], args.addon)
        return
    for package in args.packages:
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            sp.run(["dpkg-deb", "-x", package, temp], check=True)
            shutil.copyfile(
                next(root.glob("usr/lib/*/fcitx5/libnextalk.so")),
                root / "libnextalk.so",
            )
            shutil.copyfile(
                root / "usr/share/fcitx5/addon/nextalk.conf", root / "nextalk.conf"
            )
            print("测试升级", package.name, flush=True)
            code = isolated(
                [
                    sys.executable,
                    str(Path(__file__).resolve()),
                    "--worker",
                    "--addon",
                    str(args.addon.resolve()),
                    temp,
                ],
                75,
            )
            check(code == 0, "升级验证失败")


if __name__ == "__main__":
    main()
