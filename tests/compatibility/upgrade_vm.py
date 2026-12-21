"""通过临时 KVM 覆盖盘验证 DEB 原地升级，安装操作只发生在虚拟机里。"""

import argparse
import shutil
import subprocess as sp
import tempfile
from pathlib import Path

from vm import BUILD, HERE, boot, overlay

PREPARE = """
export DEBIAN_FRONTEND=noninteractive
apt-get -q -o Acquire::Retries=2 update
apt-get -q -y --no-install-recommends install fcitx5 fcitx5-frontend-gtk3 dbus-user-session bzip2 libgomp1
"""

GUEST = r"""
mount -o ro /dev/disk/by-label/NTUPGRADE /mnt
dpkg -i /mnt/old.deb
uid=$(id -u tester)
runtime=/run/user/$uid
loginctl enable-linger tester
systemctl start user@$uid.service
as_tester() {
    runuser -u tester -- env DISPLAY=:93 GTK_IM_MODULE=fcitx XDG_SESSION_TYPE=x11 \
        XDG_RUNTIME_DIR="$runtime" DBUS_SESSION_BUS_ADDRESS="unix:path=$runtime/bus" "$@"
}
cd /home/tester
as_tester Xvfb :93 -screen 0 1024x768x24 -nolisten tcp -noreset &
for i in {1..80}; do [ -S /tmp/.X11-unix/X93 ] && break; sleep 0.1; done
as_tester fcitx5 -D --disable=wayland,waylandim,classicui,notificationitem &
export NT_SOCKET="$runtime/nextalk-fcitx5.sock"
python3 - <<'GUEST_PY'
import os, socket, struct, subprocess, time, sys
sys.path.insert(0, "/mnt")
from self_test import wait
path = os.environ["NT_SOCKET"]
wait(lambda: os.path.exists(path), 10)
with socket.socket(socket.AF_UNIX) as client:
    client.settimeout(5)
    client.connect(path)
    client.sendall(struct.pack("<I", 1) + b"x")
    assert client.recv(1) in (b"\x01", b"\x02")
    start = time.monotonic()
    subprocess.run(["dpkg", "-i", "/mnt/new.deb"], check=True,timeout=80)
    assert not client.recv(1)
    print("NT_UPGRADE_SECONDS=%.2f" % (time.monotonic() - start))
GUEST_PY
as_tester python3 - <<'GUEST_PY'
import json, os, socket, struct, subprocess, sys
from pathlib import Path
sys.path.insert(0, "/mnt")
from self_test import wait, window
data = subprocess.check_output(["nextalk", "doctor", "--json"], text=True, timeout=45)
assert json.loads(data.splitlines()[-1])["fcitxStatus"] == "listening"
with subprocess.Popen(["python3", "/mnt/self_test.py", "gtk3", "nt-upgrade"]) as editor:
    try:
        window("^nt-upgrade$")
        def focused():
            info = subprocess.check_output(["gdbus","call","--session","--dest","org.fcitx.Fcitx5",
                "--object-path","/controller","--method","org.fcitx.Fcitx.Controller1.DebugInfo"],text=True)
            return any("program:nt-receiver " in line and line.endswith("focus:1") for line in info.split(r"\n"))
        wait(focused, 8)
        text = "升级验证 Nextalk 123"
        payload = text.encode()
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(4)
            client.connect(os.environ["XDG_RUNTIME_DIR"] + "/nextalk-fcitx5.sock")
            client.sendall(struct.pack("<I",len(payload)) + payload)
            assert client.recv(1) == b"\x03"
        result = Path("nt-upgrade")
        wait(lambda: result.exists() and result.read_text() == text)
        print("NT_UPGRADE_EXACT=1")
    finally:
        editor.terminate()
GUEST_PY
as_tester pkill -x Xvfb || true
"""


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "base", type=Path, help="vm.py 已准备好的 Ubuntu 或 Debian 快照"
    )
    parser.add_argument("--prepare", type=Path, help="另存已补齐 Fcitx5 依赖的覆盖盘")
    parser.add_argument("--old", type=Path)
    parser.add_argument("--new", type=Path)
    args = parser.parse_args()
    out = BUILD / "vm/upgrade"
    out.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        directory = Path(tmp)
        disk = directory / "test.qcow2"
        overlay(args.base, disk)
        if args.prepare:
            if args.prepare.exists():
                parser.error("准备阶段必须使用新文件")
            boot(disk, directory, PREPARE, out / "prepare.log", True, 600)
            disk.rename(args.prepare)
            return
        if not args.old or not args.new:
            parser.error("请提供 --old 和 --new 两个 DEB 安装包")
        files = directory / "packages"
        files.mkdir()
        shutil.copyfile(args.old, files / "old.deb")
        shutil.copyfile(args.new, files / "new.deb")
        shutil.copyfile(HERE / "self_test.py", files / "self_test.py")
        sp.run(
            [
                "genisoimage",
                "-quiet",
                "-R",
                "-V",
                "NTUPGRADE",
                "-o",
                directory / "tests.iso",
                files,
            ],
            check=True,
        )
        text = boot(disk, directory, GUEST, out / (args.old.name + ".log"), False, 185)
        if "NT_UPGRADE_EXACT=1\n" not in text:
            raise RuntimeError("没有收到逐字读回结果")
        print(args.old.name, "→", args.new.name)
        print(
            "\n".join(
                line for line in text.splitlines() if line.startswith("NT_UPGRADE_")
            )
        )


if __name__ == "__main__":
    main()
