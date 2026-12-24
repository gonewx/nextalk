#!/usr/bin/env bash
# 在一次性容器中以 root 安装打好的包，确认依赖声明齐全、程序能启动、卸载干净。
# 用法：test-package-install.sh <deb、rpm 或 pkg.tar.zst>
# 本机运行：docker run --rm -v "$PWD:/app:ro" -w /app debian:12 bash scripts/test/test-package-install.sh dist/xxx.deb
set -eEuo pipefail
trap 'echo "失败：第 $LINENO 行" >&2' ERR
[[ -e /.dockerenv || -n "${container:-}" ]] || { echo "只能在容器中运行" >&2; exit 1; }
package=$(realpath "$1")
export DEBIAN_FRONTEND=noninteractive

# 只装包本身声明的必需依赖，才能发现漏掉的声明。Xvfb 等测试工具最后再装。
case "$package" in
    *.deb)
        apt-get update -qq
        install_package() { apt-get install -y -qq --no-install-recommends "$package"; }
        install_tools() { apt-get install -y -qq --no-install-recommends xvfb xauth; }
        remove_package() { apt-get remove -y -qq nextalk; }
        ;;
    *.rpm)
        install_package() { dnf install -y -q --setopt=install_weak_deps=False "$package"; }
        install_tools() { dnf install -y -q --setopt=install_weak_deps=False xorg-x11-server-Xvfb xauth; }
        remove_package() { dnf remove -y -q nextalk; }
        ;;
    *.pkg.tar.zst)
        pacman -Syu --noconfirm --disable-download-timeout >/dev/null
        install_package() { pacman -U --noconfirm --disable-download-timeout "$package"; }
        install_tools() { pacman -S --noconfirm --disable-download-timeout xorg-server-xvfb xorg-xauth; }
        remove_package() { pacman -R --noconfirm nextalk; }
        ;;
    *) echo "不认识的包：$package" >&2; exit 2 ;;
esac

install_package >/tmp/install.log 2>&1 || { tail -40 /tmp/install.log >&2; exit 1; }
echo "通过 安装"

missing=0
while IFS= read -r -d '' file; do
    [[ $(head -c 4 "$file") == $'\x7fELF' ]] || continue
    # 只依赖随包程序的库由程序自己的目录提供。
    lost=$(LD_LIBRARY_PATH=/opt/nextalk/lib:/opt/nextalk/lib/llama ldd "$file" 2>/dev/null | grep 'not found' || true)
    if [[ -n "$lost" ]]; then echo "$file 缺少：$lost" >&2; missing=1; fi
done < <(find /opt/nextalk -type f \( -name '*.so*' -o -perm -u+x \) -print0)
[[ $missing == 0 ]]
echo "通过 共享库齐全"

# 按名字加载，ldd 看不到。
command -v python3 >/dev/null
python3 -I -c 'import ctypes; [ctypes.CDLL(n) for n in ("libpulse.so.0", "libpulse-simple.so.0")]'
/opt/nextalk/lib/llama/llama-server --version >/dev/null 2>&1
nextalk-toggle hide
echo "通过 附带程序"

install_tools >/tmp/install.log 2>&1 || { tail -40 /tmp/install.log >&2; exit 1; }
expected=$(sed -n 's/^app_version:[^0-9]*\([0-9.]*\).*/\1/p' version.yaml)
output=$(HOME=/tmp XDG_RUNTIME_DIR=/tmp timeout 60 xvfb-run -a nextalk version)
grep -qF "$expected" <<<"$output" || { echo "版本不是 $expected：$output" >&2; exit 1; }
echo "通过 启动程序"

remove_package >/tmp/install.log 2>&1 || { tail -40 /tmp/install.log >&2; exit 1; }
[[ ! -e /opt/nextalk && ! -L /usr/bin/nextalk && ! -L /usr/bin/nextalk-toggle && ! -e /run/nextalk ]]
echo "通过 卸载"
