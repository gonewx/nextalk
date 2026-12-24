# 构建与发布指南

简体中文 | [English](build-and-release.md)

本文档面向 **维护者与深度贡献者**，完整串联 Nextalk 从「改一行代码」到「用户能下载安装包」的全链路：版本管理 → 本地构建 → 打包 → 发布 → CI/CD。

> 只想快速跑通本地编译？请看 [Docker 跨发行版编译指南](docker-build-guide_zh.md)。
> 只想安装使用？请看 [README](../README_zh.md)。

---


## v0.4.0 发布补充

下文旧版本号用于演示递增规则，实际应用和插件版本以 `version.yaml` 为准。

- **先提交功能改动**：`release.sh` 仅提交 `version.yaml`、`README.md` 和 `README_zh.md`，不会代为提交功能代码。发布前也应同步中英文使用说明、架构文档、`CHANGELOG.md` 和 GitHub Release 正文。
- **版本同步**：脚本不直接更新 `pubspec.yaml`，CI 构建时会同步。维护者应确保仓库中的 `pubspec.yaml` 也与新版本一致。
- **SDK 兼容**：发布镜像使用 Flutter 3.32.5。v0.4.0 的设备下拉框使用兼容的 `value` 参数；较新 SDK 支持的 `initialValue` 在该镜像中不可用。
- **RPM 暂存目录**：`build-pkg.sh` 将内容放在 `%{_topdir}/BUILD/staging`。模板应从该固定路径复制，不能依赖新版 RPM 会重写的 `%{_builddir}`。
- **完成标准**：脚本输出成功仅表示代码和标签已推送；仍需等待 Actions 完成，并核对 Release 的 DEB/RPM 附件。已正式发布的版本不迁移标签；构建失败且未生成 Release 时，可用 `current` 补发修复后的提交。
- **验证记录**：v0.4.0 的 862 项测试通过、6 项跳过，Docker 构建与打包通过。静态分析有 88 条既有问题，无新增问题，但命令仍非零；干净发行版安装验证尚未完成。详见 [更新日志](../CHANGELOG.md)。


## 全链路一图流

一次正式发布，代码要经过下面这条流水线。左半是维护者在本地做的事，右半是打 tag 后 GitHub Actions 自动完成的事。

```mermaid
flowchart TD
    subgraph local["本地 (维护者手动)"]
        A[编辑 version.yaml<br/>或用 release.sh 递增] --> B[sync-version<br/>版本同步到 pubspec.yaml]
        B --> C[flutter build linux<br/>+ cmake/make 插件]
        C --> D[build-pkg.sh<br/>打包 DEB/RPM]
    end

    subgraph release["release.sh (一条命令)"]
        E[更新 version.yaml] --> F[git commit] --> G[git push main] --> H[git tag v*<br/>git push tag]
    end

    subgraph ci["GitHub Actions (自动)"]
        I[tag v* 触发 release.yml] --> J[拉取 builder 镜像<br/>ghcr.io]
        J --> K[容器内构建<br/>Flutter + 插件]
        K --> L[build-pkg.sh<br/>--skip-build]
        L --> M[上传 artifacts<br/>各发行版安装测试]
        I --> N[桌面兼容性测试]
        M --> O[全部通过后<br/>创建 GitHub Release]
        N --> O
    end

    H -.触发.-> I
    style local fill:#e3f2fd
    style release fill:#fff3e0
    style ci fill:#e8f5e9
```

**两条路径，同一套脚本：**

- **本地手动**（`build → build-pkg.sh`）：用于开发验证、临时出包。
- **CI 自动**（`release.sh` 打 tag → `release.yml`）：正式发布走这条，产物直接挂到 GitHub Release。

关键设计：CI 里跑的 `build-pkg.sh` 和本地是同一个脚本，只是加了 `--skip-build`（复用容器已构建的产物）。**打包逻辑只有一份，不会本地和 CI 各写一套。**

---

## 一、版本管理

### 单一事实来源：`version.yaml`

所有版本号从 `version.yaml` 这一个文件流出，应用与插件版本**独立管理**：

```yaml
# Nextalk 版本配置
app_version: "0.2.8"    # Flutter 应用版本 (对用户可见，决定包名)
app_build: 1            # 构建号 (打包时拼成 0.2.8-1)
addon_version: "0.3.0"  # Fcitx5 插件版本 (独立演进)
```

为什么应用和插件版本分开？插件（C++ IPC 协议层）稳定后很少动，而应用（Flutter UI + ASR）迭代频繁。分开管理避免「UI 改个文案就被迫给插件也升个版本」。

### 版本如何流向各处

`version.yaml` 不是摆设，它通过 `sync-version` 注入到实际构建物：

```mermaid
flowchart LR
    V["version.yaml<br/>app_version: 0.2.8<br/>app_build: 1"]
    V -->|sync-version| P["pubspec.yaml<br/>version: 0.2.8+1"]
    V -->|build-pkg.sh 读取| PKG["包版本<br/>0.2.8-1"]
    P -->|--dart-define| APP["运行时 APP_VERSION<br/>(nextalk --version)"]
    PKG --> DEB["nextalk_0.2.8-1_amd64.deb"]
    PKG --> RPM["nextalk-0.2.8-1.x86_64.rpm"]
```

- **`sync-version`**（Makefile 目标，被 `build-flutter` 自动前置调用）：把 `app_version+app_build` 写进 `voice_capsule/pubspec.yaml` 的 `version:` 字段。你**几乎不需要手动改 pubspec.yaml**。
- **`--dart-define=APP_VERSION`**：`build-pkg.sh` 构建时把版本号注入 Dart 运行时，`nextalk --version` 读的就是它。
- **`build-pkg.sh`** 独立地从 `version.yaml` 读 `app_version`/`app_build`，拼成包版本 `0.2.8-1`（DEB）或拆成 `Version=0.2.8 Release=1`（RPM）。

> ⚠️ **注意版本分隔符**：Flutter/pubspec 用 `+`（`0.2.8+1`），Debian/RPM 包用 `-`（`0.2.8-1`）。CI 的 `Extract version` 步骤专门做了 `+ → -` 的转换。

### 查看与递增版本

```bash
make version                 # 打印当前版本
./scripts/release.sh patch   # 递增补丁号 0.2.8 → 0.2.9 (下一节详述)
```

递增规则遵循 [语义化版本](https://semver.org/lang/zh-CN/)：`major.minor.patch`。

---

## 二、本地构建

三种构建方式，按场景选择：

| 方式 | 命令 | 何时用 |
|------|------|--------|
| 本地直接构建 | `make build` | 日常开发，你的机器就是目标系统 |
| Docker 构建 | `make docker-build` | **发布前**，保证跨发行版兼容（详见 [Docker 指南](docker-build-guide_zh.md)） |
| 打包构建 | `make package` | 构建 + 打包一步到位 |

### 本地直接构建

```bash
make build            # 构建全部 (Flutter 客户端 + Fcitx5 插件)
make build-flutter    # 仅 Flutter 客户端 (自动前置 sync-version)
make build-addon      # 仅 Fcitx5 插件
```

产物路径：

| 组件 | 路径 |
|------|------|
| Flutter 应用 | `voice_capsule/build/linux/x64/release/bundle/` |
| Fcitx5 插件 | `addons/fcitx5/build/libnextalk.so` |

### 为什么发布要用 Docker 构建

在高版本系统（Ubuntu 24.04、Fedora 40+）上编译的二进制会依赖新版 GLib 符号（如 `g_once_init_enter_pointer`），无法在旧系统运行。Docker 构建基于 Ubuntu 22.04，产物向下兼容。**正式发布务必走 Docker 构建**——CI 也是这么做的。详见 [Docker 跨发行版编译指南](docker-build-guide_zh.md)。

---

## 三、打包（DEB / RPM / Arch）

`scripts/build-pkg.sh` 负责把构建产物打成系统安装包。

### 用法

```bash
./scripts/build-pkg.sh --deb           # 仅 DEB (Debian/Ubuntu)
./scripts/build-pkg.sh --rpm           # 仅 RPM (Fedora/CentOS/RHEL)
./scripts/build-pkg.sh --arch          # 仅 Arch (makepkg；非 Arch 主机自动使用 archlinux:base-devel 容器)
./scripts/build-pkg.sh --all           # 三种都打
./scripts/build-pkg.sh --all --rebuild # 强制重新构建后打包
```

| 选项 | 说明 |
|------|------|
| `--deb` / `--rpm` / `--arch` / `--all` | 目标包格式 |
| `--clean` | 清理暂存目录后退出 |
| `--rebuild` | 忽略已有产物，强制重新构建 |
| `--skip-build` | **跳过构建**，直接用现有产物打包（CI 与「Docker 构建 + 本地打包」组合用） |

产物输出到 `dist/`：

```
dist/nextalk_0.2.8-1_amd64.deb
dist/nextalk-0.2.8-1.x86_64.rpm
dist/nextalk-0.2.8-1-x86_64.pkg.tar.zst
```

### 打包模板

包的元数据来自 `packaging/` 下的模板，`build-pkg.sh` 用 `sed` 把 `{{VERSION}}`、`{{INSTALLED_SIZE}}` 等占位符替换成实际值：

```
packaging/
├── deb/
│   ├── control.template   # 依赖声明、维护者、描述
│   ├── postinst           # 安装后脚本 (重启 Fcitx5 加载插件)
│   ├── prerm              # 卸载前脚本
│   └── nextalk.desktop    # 桌面入口
├── rpm/
│   └── nextalk.spec.template
└── arch/
    ├── PKGBUILD.template  # 发布页 Arch 包 (打包预编译产物)
    └── nextalk.install    # pacman 安装钩子
```

修改依赖、描述、安装钩子时改这些模板，而不是改脚本。

### 推荐的发布构建工作流

本地手动出一个可分发的包（跨发行版兼容）：

```bash
# 0. 首次构建先下载 llama-server（润色和翻译用）
./scripts/fetch-llama.sh

# 1. Docker 构建（保证兼容性）
./scripts/docker-build.sh --clean

# 2. 复用产物打包（跳过重复构建）
./scripts/build-pkg.sh --all --skip-build
```

或者用 Docker 一步到位：

```bash
make docker-package-all   # 容器内构建 + 打包 DEB/RPM
```

---

## 四、发布（release.sh）

`scripts/release.sh` 是**触发正式发布的唯一入口**。它不亲自构建，而是「更新版本 → 提交 → 打 tag → 推送」，把打 tag 这一动作作为信号交给 CI。

### 用法

```bash
./scripts/release.sh [current|patch|minor|major] ["提交信息"]
```

| 参数 | 行为 |
|------|------|
| `current` | 用 `version.yaml` 当前版本发布，**不递增**（补发、重打 tag 用） |
| `patch` | `0.2.8 → 0.2.9` |
| `minor` | `0.2.8 → 0.3.0` |
| `major` | `0.2.8 → 1.0.0` |

对应的 Makefile 快捷方式：

```bash
make release MSG="发布说明"          # = release.sh current
make release-patch MSG="修复冷启动"  # = release.sh patch
make release-minor MSG="新增引擎切换"
make release-major MSG="架构重构"
```

### 内部流程

```mermaid
sequenceDiagram
    participant U as 维护者
    participant R as release.sh
    participant G as Git/GitHub
    participant CI as GitHub Actions

    U->>R: ./scripts/release.sh patch "修复xxx"
    R->>R: 检查工作区是否干净 (脏则询问)
    R->>U: 确认发布 v0.2.9? (y/N)
    U->>R: y
    R->>R: [1/4] 更新 version.yaml (bump 模式)，同步 README 安装命令版本号
    R->>G: [2/4] git commit -m "chore: 更新版本至 v0.2.9"
    R->>G: [3/4] git push origin main
    R->>G: [4/4] git tag v0.2.9 + git push tag
    G-->>CI: tag v* 触发 release.yml
    CI->>CI: 构建 + 打包 + 创建 Release
```

**四步执行**：
1. **更新版本号**（仅 `patch/minor/major`；`current` 跳过）
2. **提交更改** — commit message 为 `chore: 更新版本至 vX.Y.Z`，附上你传入的说明
3. **推送 main**
4. **打 tag 并推送** — 这一步是触发 CI 的信号

> 脚本只能在 `main` 分支上运行，本地 `main` 落后于远端时会拒绝，先运行 `git pull`。

> ⚠️ 发布前脚本会检查工作区是否干净。有未提交更改会提示你确认，别在脏工作区盲目回车。

### 一次典型发布

```bash
# 确保在 main 分支、工作区干净、改动已合入
git checkout main && git pull

# 递增补丁版本并发布，触发 CI 出包
./scripts/release.sh patch "修复模型下载在弱网下超时的问题"

# 之后到 GitHub Actions 观察 CI，产物会自动挂到 Release 页
```

---

## 五、CI/CD（GitHub Actions）

三个 workflow 各司其职：

| Workflow | 触发条件 | 职责 |
|----------|---------|------|
| `docker.yml` | `docker/**` 变更推到 main | 构建 builder 镜像并推到 `ghcr.io` |
| `release.yml` | 推送 `v*` tag（或手动） | 用 builder 镜像构建、打包，测试全部通过后发 Release |
| `compatibility.yml` | PR、推送到 main、每周定时，以及被 `release.yml` 调用 | Flutter 测试（开发用和发布用两个版本）、静态检查、脚本测试和桌面兼容性测试 |

### builder 镜像（docker.yml）

发布构建依赖一个**预构建的编译环境镜像** `ghcr.io/<owner>/nextalk-builder:u22`（Ubuntu 22.04 + Flutter + Fcitx5 开发库）。它只在 `docker/` 目录变化时才重建并推送，因此正式发布时 CI 直接拉现成镜像，省去每次重装工具链的时间。

`release.yml` 按固定摘要拉取镜像，不跟随 `u22` 标签。镜像重建后，要把 `release.yml` 里的 `BUILDER_IMAGE` 更新为新摘要，否则发布仍用旧镜像。各 action 也固定到提交。

```mermaid
flowchart LR
    A[docker/ 变更 push main] --> B[docker.yml 触发]
    B --> C[docker buildx 构建]
    C --> D["推送 ghcr.io/.../nextalk-builder:u22"]
    D -.被 release.yml 拉取.-> E[发布构建复用]
```

### 发布流水线（release.yml）

打 `v*` tag 后，`release.yml` 先核对标签与 `version.yaml` 一致，再同时运行兼容性测试和下面的构建：

```mermaid
flowchart TD
    T[push tag v*] --> V[核对标签与 version.yaml]
    V --> L1[登录 ghcr.io]
    V --> C[compatibility.yml<br/>完整测试]
    L1 --> L2[按固定摘要拉取 builder 镜像<br/>拉不到就失败]
    L2 --> L3[容器内: sync-version<br/>+ flutter build + cmake/make 插件]
    L3 --> L4[安装打包依赖<br/>dpkg-dev rpm imagemagick]
    L4 --> L5[Extract version<br/>pubspec 版本 + → -]
    L5 --> L6["build-pkg.sh --deb/--rpm/--arch/--portable --skip-build"]
    L6 --> L7[上传 artifacts<br/>deb / rpm / pkg.tar.zst / tar.gz 保留 30 天]
    L7 --> I["安装测试<br/>Debian 12/13、Ubuntu 24.04、Fedora 43、Arch"]
    I --> L8["创建 GitHub Release<br/>generate_release_notes: true"]
    C --> L8
```

几个关键点：

- **测试通过才发布**：兼容性测试、构建或任一发行版的安装测试失败，都不会创建 Release。安装测试在干净容器里安装、启动、卸载，见 `scripts/test/test-package-install.sh`。
- **`--skip-build`**：容器已经构建过产物，打包步骤直接复用，不重复编译。
- **版本注入**：CI 在容器内自己跑了一遍 `sync-version` 逻辑（从 `version.yaml` 同步到 pubspec），保证 CI 与本地版本一致。
- **预发布判定**：tag 含 `-alpha` / `-beta` / `-rc` 时自动标记为 prerelease。所以想发预览版，打 `v0.3.0-rc1` 这样的 tag 即可。
- **Release Notes**：`generate_release_notes: true` 会根据两个 tag 间的 commit/PR 自动生成变更说明。
- **手动触发**：`release.yml` 支持 `workflow_dispatch`，可在不打 tag 的情况下手动跑，只构建和测试。要发 Release，运行时选择 `v*` 标签并勾选 `create_release`。

### 权限要求

- `release.yml` 只有发布任务有 `contents: write`（创建 Release），构建任务用 `packages: read`（拉镜像）。
- `docker.yml` 需要 `packages: write`（推镜像）。
- 均使用内置 `GITHUB_TOKEN`，无需额外配置 secret。

---

## 六、发布 Checklist

涉及 Linux 文字输入的版本，建议在发布前按[兼容性测试指南](compatibility.md)分别查看严格桌面矩阵、KDE 无插件和 KVM 结果。发布工作流会先运行兼容性工作流，不通过就不发布。KVM 用例从只读 ISO 加载调试构建，安装包、桌面登录和升级仍需在目标系统上另行验证。

正式发一个版本前，逐项确认：

- [ ] 代码已合入 `main`，`make test` 与 `make analyze` 通过
- [ ] 若有面向用户的变化，`README` / `CHANGELOG`（如有）已更新
- [ ] 确认 `version.yaml` 里 `app_version` 递增方式符合语义化版本
- [ ] 工作区干净（`git status` 无残留）
- [ ] 运行 `./scripts/release.sh <patch|minor|major> "说明"`
- [ ] 在 [GitHub Actions](https://github.com/gonewx/nextalk/actions) 观察 `release.yml` 跑通
- [ ] 检查 Release 页的 DEB/RPM/Arch 产物、免插件便携包与自动生成的 Release Notes
- [ ] 在干净的目标发行版上验证安装：`sudo apt install ./包名` / `sudo dnf install ./包名` / `sudo pacman -U 包名`

---

## 附录：命令速查

| 目的 | 命令 |
|------|------|
| 查看当前版本 | `make version` |
| 本地构建全部 | `make build` |
| Docker 构建（跨发行版） | `make docker-build` |
| 本地打包 DEB+RPM | `./scripts/build-pkg.sh --all` |
| Docker 构建 + 打包 | `make docker-package-all` |
| 复用产物打包 | `./scripts/build-pkg.sh --all --skip-build` |
| 递增补丁版本并发布 | `./scripts/release.sh patch "说明"` |
| 用当前版本重新发布 | `./scripts/release.sh current "说明"` |

---

**相关文档：**

- [Docker 跨发行版编译指南](docker-build-guide_zh.md) — 编译环境细节
- [架构文档](architecture_zh.md) — 系统设计
- [开发陷阱](development-pitfalls_zh.md) — 踩坑记录
