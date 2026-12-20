"""用指定的 cloud-init qcow2 镜像构建测试快照，真实宿主不需要 sudo。"""

import argparse
import json
import os
import shutil
import subprocess as sp
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
BUILD = HERE.parents[1] / "build/compat"
PROFILES = {
    "ubuntu": "xvfb xauth xdotool xclip x11-xserver-utils dbus-x11 python3-gi gir1.2-gtk-3.0 "
    "gir1.2-gtk-4.0 libayatana-appindicator3-1 libgl1-mesa-dri libegl1 libgl1 "
    "libxtst6 libatspi2.0-0 fonts-noto-cjk python3-pyqt5 python3-pyqt6",
    "fedora": "xorg-x11-server-Xvfb xorg-x11-xauth xdotool xclip xmodmap dbus-daemon "
    "python3-gobject gtk3 gtk4 libayatana-appindicator-gtk3 mesa-dri-drivers "
    "libXtst at-spi2-core python3-qt5 python3-pyqt6",
}
PROFILES["debian"] = PROFILES["ubuntu"]


def boot(disk, directory, script, log, network, timeout):
    seed = directory / "seed"
    seed.mkdir()
    (seed / "meta-data").write_text(f"instance-id: nextalk-{time.time_ns()}\n")
    (seed / "user-data").write_text(
        """#!/bin/bash
trap 'result=$?; set +e; echo NT_EXIT=$result; systemctl poweroff' EXIT
exec >/dev/ttyS1 2>&1
set -ex
"""
        + script
    )
    iso = directory / "seed.iso"
    sp.run(
        [
            "genisoimage",
            "-quiet",
            "-rock",
            "-joliet",
            "-volid",
            "cidata",
            "-o",
            iso,
            seed,
        ],
        check=True,
    )
    args = [
        "qemu-system-x86_64",
        "-accel",
        "kvm",
        "-cpu",
        "host",
        "-m",
        "3072",
        "-smp",
        "2",
        "-display",
        "none",
        "-monitor",
        "none",
        "-no-reboot",
        "-serial",
        f"file:{log}.boot",
        "-serial",
        f"file:{log}",
        "-nic",
        "user,model=virtio-net-pci" if network else "none",
        "-drive",
        f"file={disk},format=qcow2,if=virtio",
        "-drive",
        f"file={iso},format=raw,readonly=on,if=virtio",
    ]
    if not network:
        args += [
            "-drive",
            f"file={directory / 'tests.iso'},format=raw,readonly=on,if=virtio",
        ]
    sp.run(args, timeout=timeout, check=True)
    text = log.read_text(errors="replace").replace("\r", "")
    if "NT_EXIT=0\n" not in text and "NT_REPORT_END\n" not in text:
        raise RuntimeError(f"虚拟机未完成测试，检查 {log}")
    return text


def overlay(base, output):
    sp.run(
        [
            "qemu-img",
            "create",
            "-q",
            "-f",
            "qcow2",
            "-F",
            "qcow2",
            "-b",
            base.resolve(),
            output,
            "12G",
        ],
        check=True,
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("profile", choices=PROFILES)
    parser.add_argument("--prepare", type=Path, help="已校验的 cloud-init qcow2 镜像")
    parser.add_argument("--timeout", type=int, default=1200)
    args = parser.parse_args()
    if not os.access("/dev/kvm", os.R_OK | os.W_OK):
        parser.error("当前用户不能访问 KVM")
    out = BUILD / "vm" / args.profile
    out.mkdir(exist_ok=True, parents=True)
    base = out / "ready.qcow2"
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        directory = Path(tmp)
        disk = directory / "copy.qcow2"
        if args.prepare:
            if not args.prepare.is_file() or args.prepare.resolve() == base.resolve():
                parser.error("需要独立的原始镜像")
            overlay(args.prepare, disk)
            install = (
                "dnf -y install"
                if args.profile == "fedora"
                else """
export DEBIAN_FRONTEND=noninteractive
apt-get -q -o Acquire::Retries=2 -o Acquire::http::Timeout=15 update
apt-get -q -y --no-install-recommends install"""
            )
            boot(
                disk,
                directory,
                f"""
. /etc/os-release
test "$ID" = {args.profile}
{install} {PROFILES[args.profile]}
id tester || useradd -m tester
""",
                out / "prepare.log",
                True,
                args.timeout,
            )
            disk.replace(base)
            return
        if not base.exists():
            parser.error("请先使用 --prepare 准备测试镜像")
        overlay(base, disk)
        payload = directory / "payload"
        shutil.copytree(
            HERE, payload / "suite", ignore=shutil.ignore_patterns("__pycache__")
        )
        shutil.copytree(BUILD / "app/build/linux/x64/debug/bundle", payload / "bundle")
        sp.run(
            [
                "genisoimage",
                "-quiet",
                "-R",
                "-V",
                "NTTEST",
                "-o",
                directory / "tests.iso",
                payload,
            ],
            check=True,
        )
        text = boot(
            disk,
            directory,
            """
mount -o ro /dev/disk/by-label/NTTEST /mnt
cp -r /mnt/. /home/tester/
chown -R tester:tester /home/tester
cd /home/tester
status=0
runuser -u tester -- python3 suite/run.py --bundle bundle --suite x11 --strict --out results || status=$?
set +x
echo NT_REPORT_BEGIN
cat results/results.json
echo
echo NT_REPORT_END
exit "$status"
""",
            out / "test.log",
            False,
            args.timeout,
        )
        report = json.loads(
            text.split("NT_REPORT_BEGIN\n")[-1].split("\nNT_REPORT_END")[0]
        )
        from run import report as render

        print(report["system"], report["summary"])
        result = render(out, report["tests"], report["system"], kvm=True)
        if result or "NT_EXIT=0\n" not in text:
            raise SystemExit(1)


if __name__ == "__main__":
    main()
