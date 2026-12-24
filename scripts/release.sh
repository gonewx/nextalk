#!/bin/bash
# Nextalk 发布脚本
# 用法: ./scripts/release.sh [current|patch|minor|major] [提交信息]
# 示例: ./scripts/release.sh current "发布新版本"
#       ./scripts/release.sh patch "修复冷启动问题"
# current: 使用 version.yaml 中的当前版本（不递增）
# patch/minor/major: 自动递增版本号

set -e

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# 项目根目录
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "$SCRIPT_DIR")"
VERSION_FILE="$PROJECT_ROOT/version.yaml"

# 读取当前版本
get_current_version() {
    grep -E '^app_version:' "$VERSION_FILE" | sed 's/app_version:[[:space:]]*"\?\([0-9.]*\)"\?/\1/'
}

# 计算新版本
bump_version() {
    local version=$1
    local type=$2

    IFS='.' read -r major minor patch <<< "$version"

    case $type in
        major)
            major=$((major + 1))
            minor=0
            patch=0
            ;;
        minor)
            minor=$((minor + 1))
            patch=0
            ;;
        patch|*)
            patch=$((patch + 1))
            ;;
    esac

    echo "$major.$minor.$patch"
}

# 更新 version.yaml
update_version_file() {
    local new_version=$1
    sed -i "s/^app_version:.*/app_version: \"$new_version\"/" "$VERSION_FILE"
}

# 同步 README 安装命令中的包版本号（nextalk_X.Y.Z-N_amd64.deb / nextalk-X.Y.Z-N.x86_64.rpm / nextalk-X.Y.Z-N-x86_64.pkg.tar.zst）
update_readme_versions() {
    local new_version=$1
    local build
    build=$(grep -E '^app_build:' "$VERSION_FILE" | sed 's/app_build:[[:space:]]*"\?\([0-9]*\)"\?.*/\1/')
    build=${build:-1}
    local readme
    for readme in "$PROJECT_ROOT/README.md" "$PROJECT_ROOT/README_zh.md"; do
        [[ -f "$readme" ]] || continue
        sed -i -E \
            -e "s/nextalk_[0-9]+\.[0-9]+\.[0-9]+-[0-9]+_amd64\.deb/nextalk_${new_version}-${build}_amd64.deb/g" \
            -e "s/nextalk-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+\.x86_64\.rpm/nextalk-${new_version}-${build}.x86_64.rpm/g" \
            -e "s/nextalk-[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-x86_64\.pkg\.tar\.zst/nextalk-${new_version}-${build}-x86_64.pkg.tar.zst/g" \
            "$readme"
    done
}

# 主流程
main() {
    cd "$PROJECT_ROOT"

    # 参数解析
    BUMP_TYPE="${1:-current}"
    COMMIT_MSG="$2"

    # 验证参数
    if [[ ! "$BUMP_TYPE" =~ ^(current|patch|minor|major)$ ]]; then
        echo -e "${RED}错误: 版本类型必须是 current, patch, minor 或 major${NC}"
        echo "用法: $0 [current|patch|minor|major] [提交信息]"
        echo "  current: 使用 version.yaml 中的当前版本（不递增）"
        echo "  patch/minor/major: 自动递增版本号"
        exit 1
    fi

    # 推送的是 main，标签却打在当前提交上，两者必须是同一条线，否则会把没有合并的代码发布出去
    if [[ "$(git symbolic-ref --short -q HEAD)" != main ]]; then
        echo -e "${RED}错误: 只能从 main 分支发布，当前在 $(git symbolic-ref --short -q HEAD || echo 游离提交)${NC}"
        exit 1
    fi
    git fetch --quiet origin main
    if ! git merge-base --is-ancestor FETCH_HEAD HEAD; then
        echo -e "${RED}错误: 本地 main 落后于远端，请先运行 git pull${NC}"
        exit 1
    fi

    # 检查工作区是否干净
    if [[ -n $(git status --porcelain) ]]; then
        echo -e "${YELLOW}警告: 工作区有未提交的更改${NC}"
        git status --short
        echo "（这些更改不会进入版本提交，也不会被推送）"
        echo ""
        read -p "是否继续? (y/N) " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            exit 1
        fi
    fi

    # 获取版本信息
    CURRENT_VERSION=$(get_current_version)

    if [[ "$BUMP_TYPE" == "current" ]]; then
        NEW_VERSION="$CURRENT_VERSION"
        echo -e "${GREEN}=== Nextalk 发布 ===${NC}"
        echo "版本: v$NEW_VERSION (使用当前版本)"
    else
        NEW_VERSION=$(bump_version "$CURRENT_VERSION" "$BUMP_TYPE")
        echo -e "${GREEN}=== Nextalk 发布 ===${NC}"
        echo "当前版本: v$CURRENT_VERSION"
        echo "新版本:   v$NEW_VERSION"
        echo "类型:     $BUMP_TYPE"
    fi
    echo ""

    # 确认发布
    read -p "确认发布 v$NEW_VERSION? (y/N) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        echo "已取消"
        exit 0
    fi

    # 1. 更新版本文件（仅在 bump 模式下）
    if [[ "$BUMP_TYPE" != "current" ]]; then
        echo -e "\n${YELLOW}[1/4] 更新版本号...${NC}"
        update_version_file "$NEW_VERSION"
    else
        echo -e "\n${YELLOW}[1/4] 使用当前版本，跳过版本更新${NC}"
    fi
    update_readme_versions "$NEW_VERSION"

    # 2. 提交更改（如果有）
    echo -e "${YELLOW}[2/4] 检查并提交更改...${NC}"
    # 只提交发版涉及的文件，避免把工作区其他未提交改动带进版本提交
    # （commit 时带路径参数，即使用户事先暂存了其他文件也不会被提交）
    RELEASE_FILES=(version.yaml README.md README_zh.md)
    git add -- "${RELEASE_FILES[@]}"

    if ! git diff --cached --quiet -- "${RELEASE_FILES[@]}"; then
        if [[ -n "$COMMIT_MSG" ]]; then
            git commit -m "chore: 更新版本至 v$NEW_VERSION

- $COMMIT_MSG" -- "${RELEASE_FILES[@]}"
        else
            git commit -m "chore: 更新版本至 v$NEW_VERSION" -- "${RELEASE_FILES[@]}"
        fi
    else
        echo "版本相关文件无变化，无需提交"
    fi

    # 3. 推送代码
    echo -e "${YELLOW}[3/4] 推送代码...${NC}"
    git push origin main

    # 4. 创建并推送 tag
    echo -e "${YELLOW}[4/4] 创建 tag 并触发 CI...${NC}"

    # tag 可能已存在（如 current 模式下重新发布同一版本），需确认是否迁移到当前提交
    if git rev-parse "v$NEW_VERSION" >/dev/null 2>&1 || \
       [[ -n $(git ls-remote --tags origin "refs/tags/v$NEW_VERSION") ]]; then
        OLD_TAG_COMMIT=$(git rev-parse --short "v$NEW_VERSION" 2>/dev/null || echo "仅远端")
        echo -e "${RED}警告: tag v$NEW_VERSION 已存在 (指向 $OLD_TAG_COMMIT)${NC}"
        echo "当前提交: $(git rev-parse --short HEAD)"
        read -p "是否将 tag 迁移到当前提交? (y/N) " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            echo "已取消 tag 创建（代码已推送）"
            exit 0
        fi
        git push origin --delete "v$NEW_VERSION" 2>/dev/null || true
        git tag -d "v$NEW_VERSION" 2>/dev/null || true
    fi

    git tag "v$NEW_VERSION"
    git push origin "v$NEW_VERSION"

    echo -e "\n${GREEN}✅ 发布成功!${NC}"
    echo "版本: v$NEW_VERSION"
    echo "查看 CI: https://github.com/gonewx/nextalk/actions"
}

main "$@"
