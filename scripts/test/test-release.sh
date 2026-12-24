#!/usr/bin/env bash
# release.sh 只能从与远端一致的 main 发布。用临时仓库，不访问网络。
set -eEuo pipefail
trap 'echo "失败：第 $LINENO 行" >&2' ERR
source_dir="$(cd "$(dirname "$0")/../.." && pwd)"
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
export HOME="$root" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main

git init -q --bare "$root/origin"
git clone -q "$root/origin" "$root/work" 2>/dev/null
cd "$root/work"
mkdir scripts
cp "$source_dir/scripts/release.sh" scripts/
printf 'app_version: "1.2.3"\napp_build: 1\n' >version.yaml
echo nextalk_1.2.3-1_amd64.deb | tee README.md >README_zh.md
git add .
git commit -qm first
git push -q origin main

# 回答所有确认，返回退出码。
release() { yes | bash scripts/release.sh "$@" >"$root/output" 2>&1; }
refused() {
    local before
    before=$(git ls-remote origin)
    if release "$@"; then cat "$root/output" >&2; return 1; fi
    [[ $(git ls-remote origin) == "$before" && -z $(git tag) && -z $(git status --porcelain) ]]
    grep -q "$reason" "$root/output"
}
set +o pipefail

git switch -qc feature
git commit -q --allow-empty -m unmerged
reason='main 分支'
refused patch
echo "通过 其他分支不能发布"

git switch -q --detach
refused patch
echo "通过 游离提交不能发布"

git switch -q main
git clone -q "$root/origin" "$root/other"
git -C "$root/other" commit -q --allow-empty -m newer
git -C "$root/other" push -q origin main
reason='落后'
refused patch
echo "通过 落后于远端时不能发布"

git pull -q
release patch
[[ $(git ls-remote origin refs/tags/v1.2.4 | cut -f1) == $(git rev-parse HEAD) ]]
[[ $(git ls-remote origin refs/heads/main | cut -f1) == $(git rev-parse HEAD) ]]
grep -q 1.2.4 version.yaml
echo "通过 从 main 发布"
