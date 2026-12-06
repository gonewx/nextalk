#!/usr/bin/env bash
#
# fetch-llama.sh - 下载 llama.cpp 官方 Linux x64 CPU 构建到 libs/llama/
# 用法: scripts/fetch-llama.sh [tag]    (默认 b13024)
# 官方构建为多 CPU 变体 (libggml-cpu-*.so)，运行时自动选择。
# 如需代理: https_proxy=http://127.0.0.1:2080 scripts/fetch-llama.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
DEST="$PROJECT_ROOT/libs/llama"

TAG="${1:-b13024}"
# 各 tag 的 SHA-256 (同步记录在 libs/VERSIONS.md)
declare -A SHA256S=(
    [b13024]="a0a13d30a81bd6ed7d801f11567c6768a4b91eed237ea513b6cebabbf3520a46"
)
EXPECTED="${SHA256S[$TAG]:-}"
if [[ -z "$EXPECTED" ]]; then
    echo "未知的 tag: $TAG (请先在脚本中登记 SHA-256)" >&2
    exit 1
fi

ARCHIVE="llama-${TAG}-bin-ubuntu-x64.tar.gz"
URL="https://github.com/ggml-org/llama.cpp/releases/download/${TAG}/${ARCHIVE}"

if [[ -x "$DEST/llama-server" ]] && [[ "$(cat "$DEST/.tag" 2>/dev/null)" == "$TAG" ]]; then
    echo "libs/llama 已是 $TAG，跳过"
    exit 0
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "下载 $URL"
curl -fL --retry 3 -o "$WORK/$ARCHIVE" "$URL"

ACTUAL="$(sha256sum "$WORK/$ARCHIVE" | cut -d' ' -f1)"
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
    echo "SHA-256 校验失败: 期望 $EXPECTED, 实际 $ACTUAL" >&2
    exit 1
fi

mkdir "$WORK/x"
tar -xzf "$WORK/$ARCHIVE" -C "$WORK/x"
SRC="$WORK/x/llama-${TAG}"

rm -rf "$DEST"
mkdir -p "$DEST"
# 只保留 llama-server、共享库 (含符号链接) 和许可证，不要其他命令行工具
cp -a "$SRC"/lib*.so* "$DEST/"
# 其他命令行工具的实现库 llama-server 用不到 (见 NEEDED)，不打包
for tool in cli bench batched-bench perplexity quantize completion fit-params; do
    rm -f "$DEST/libllama-${tool}-impl.so"
done
cp -a "$SRC/llama-server" "$SRC/LICENSE" "$DEST/"
echo "$TAG" > "$DEST/.tag"

echo "已安装到 $DEST"
"$DEST/llama-server" --version 2>&1 | head -1 || true
