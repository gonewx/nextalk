# Linux 桌面兼容性测试

**Ubuntu 和 Debian 的 X11 回归、Ubuntu 的 DEB 升级验证使用独立系统镜像。** 标准桌面矩阵和 KDE 无插件测试在宿主机上启动私有桌面会话。要检查自己安装的 Nextalk，先做[隔离自检](#在安装了-nextalk-的电脑上自检)。

## 2026-12-20 本地验证记录

宿主为 Ubuntu 24.04.5 LTS，架构为 x86_64。以下是该轮工作区构建的结果。每行独立计数，相同用例在多个系统上重复执行，不能相加作为独立场景总数。

| 测试范围 | 本轮结果 | 运行环境与验证内容 |
| --- | --- | --- |
| 标准桌面矩阵 | 25/25 | 宿主机隔离会话。15 项 X11、4 项应用、Fcitx5、GNOME 扩展、2 项 KWin 插件和 2 项 Sway 用例 |
| KDE 无插件 | 2/2 | 嵌套 KWin 5.27，Portal 向 GTK 3 和 Firefox 原生 Wayland 窗口提交文字 |
| Ubuntu 24.04.5 LTS | 15/15 | KVM，基于 `noble-server-cloudimg-amd64.img` 的临时磁盘 |
| Debian 13 | 15/15 | KVM，基于 `debian-13-genericcloud-amd64.qcow2` 的临时磁盘 |
| Flutter | 1889 通过，12 跳过 | 未启用真实麦克风测试 |

标准矩阵使用 `--strict --repeat 100`。其中连续输入用例提交 100 次，最后比对完整拼接结果。KDE 无插件 Firefox 和 Sway 强制粘贴又各自独立复测 5 次，均通过。Sway 多行用例读回 330 个字符，还验证了原剪贴板恢复、富文本保护和用户中途复制。

除下述 Ubuntu DEB 升级外，本轮没有验证在每个发行版安装完整桌面、安装或升级发布包、登录后冷启动、全局快捷键及录音识别全链路。Fedora、Plasma 6、Hyprland 和开启剪贴板历史的日常桌面仍需单独验证。无头 KDE 测试中后端直接授予临时键盘会话，未验证需要用户点击确认的桌面流程。

## 2026-12-21 v0.9.0 验证记录

在 Fedora 43 虚拟机（GNOME 49.1，Wayland 会话）的真实桌面中安装 RPM，运行安装后的 Nextalk，走完按快捷键、录音、识别和上屏。声音来自虚拟麦克风播放模型自带的测试音频，目标是 GTK 3 窗口。

| 范围 | 结果 |
| --- | --- |
| 默认的 X11 语音窗口 + Fcitx5 | 不切换和连续多段都上屏。X11 与 Wayland 窗口互相切换、X11 窗口之间切换都改为复制。两个 Wayland 窗口之间切换未识别，文字进入新窗口，与已知限制一致 |
| 默认的 X11 语音窗口 + GNOME 扩展 + IBus | 不切换和连续多段都上屏。X11 与 Wayland 窗口互相切换、两个 Wayland 窗口之间切换都改为复制 |
| Wayland 语音窗口（`GDK_BACKEND=wayland`） | 两种通道不切换时都上屏，点「重试提交」也能上屏 |
| RPM | 在同一虚拟机中 0.3.2 → 0.8.5 → 0.9.0 → 卸载，真实 Fcitx5 每次都重新运行，卸载后不再加载插件 |
| DEB | 在 Ubuntu 24.04 KVM 中从 0.7.2、0.8.0、0.8.3、0.8.5 升级再卸载，结果同上 |
| Arch 包 | 在容器中从 0.8.5 升级再卸载，使用真实 pacman 和 Fcitx5，没有桌面和 systemd |

以上使用发布前的试用包。发布的提交在 GitHub Actions（Ubuntu 24.04）上跑了完整的扩展矩阵：28 项通过，1 项因没有安装 VS Code 跳过。标签上第一次运行时，Chrome 自动粘贴用例失败：程序报告已提交，输入框却没有收到文字。重跑后通过，本机隔离环境中另跑 20 次也都通过。原因很可能是恢复剪贴板过早：新版 Chromium 在粘贴途中发现剪贴板变化会放弃粘贴，目标窗口稍慢就丢字。v0.9.1 起改为按键约 2 秒后才恢复。

没有验证：真实麦克风、真实显卡、日常使用的 KDE 桌面、GNOME 45、47、48，以及浏览器、Electron 和 Qt 应用在录音途中切换。

## 验证带连接升级

v0.8.1 在 Ubuntu 24.04 KVM 中分别从 v0.7.2 和 v0.8.0 的 DEB 升级。两条路径都保留客户端连接，实际执行 dpkg 和用户服务重启，检查 `doctor` 的监听状态，并通过安装后的插件将固定文本提交到 GTK 3 窗口逐字读回。两条路径均通过。

使用已准备好的 Ubuntu 快照。准备命令只为新的覆盖盘联网安装依赖，原有快照和底层镜像需保留。正式升级在断网的临时覆盖盘中执行，旧版和新版 DEB 经只读 ISO 传入。请将对应安装包放入 `dist/`。

```bash
base=build/compat/vm/ubuntu
python3 tests/compatibility/upgrade_vm.py "$base/ready.qcow2" --prepare "$base/upgrade.qcow2"
for old in 0.7.2 0.8.0; do
  python3 tests/compatibility/upgrade_vm.py "$base/upgrade.qcow2" \
    --old "dist/nextalk_${old}-1_amd64.deb" --new dist/nextalk_0.8.1-1_amd64.deb || exit 1
done
```

CI 在扩展矩阵中另跑轻量测试，下载并校验三个历史 DEB，解包旧插件，在私有 Xvfb 和 D-Bus 中执行实际的退出等待及监听检查，模拟用户切换，并用半个消息头验证新插件不会卡在读取。此步骤不运行 dpkg 安装脚本。可用以下命令本地复现。

```bash
make compatibility-build
bash scripts/test/test-restart-fcitx5.sh
python3 tests/compatibility/upgrade.py dist/nextalk_{0.7.2,0.8.0,0.8.3}-1_amd64.deb
```

## 验证多个显示服务同时有焦点

虚拟屏幕里的程序连着桌面的 D-Bus 时，会和用户的窗口同时被 Fcitx5 视为有焦点。以下测试在私有环境中运行嵌套 GNOME Shell 和真实 Fcitx5，确认文字进入用户的 Wayland 窗口，切到 XWayland 窗口后进入该窗口。需要 `bwrap`、`gnome-shell`、`Xvfb`、`xdotool`、`x11-utils` 和 Python GTK 3 绑定。

```bash
make compatibility-build
python3 tests/compatibility/focus_target.py build/compat/addon
```

## 验证录音途中切换输入位置

录音开始时，应用让 Fcitx5 插件记住当前的输入上下文。提交时如果确认已经换成别的输入位置，插件不提交，应用改为复制并提示。以下测试在私有 Xvfb 和总线中运行真实 Fcitx5 和 GTK 3 窗口，逐项核对插件的回复和实际收到文字的窗口，包括切换窗口和输入框、重建输入框、程序退出、断线和格式错误的请求。不需要 GNOME，需要 `bwrap`、`Xvfb`、`xdotool`、`x11-utils`、`fcitx5-frontend-gtk3` 和 Python GTK 3 绑定。

```bash
make compatibility-build
python3 tests/compatibility/target_protocol.py build/compat/addon
```

要检查新版应用能否配合旧插件上屏，从历史 DEB 解出 `libnextalk.so` 和 `nextalk.conf`，放进同一个目录再运行：

```bash
python3 tests/compatibility/run.py --suite fcitx5 --addon <目录>
```

v0.8.5 及更早的插件不支持记住输入位置，会照常上屏，`moved` 用例会跳过并写明原因，因此不加 `--strict`。v0.7.2 的插件不报告有没有焦点，测试跳过这一步，只核对文字。

GNOME 上使用 text-input 的 Wayland 原生窗口共用一个输入上下文，插件分不清在它们之间的切换，仍会上屏到新窗口。

## 在安装了 Nextalk 的电脑上自检

```bash
nextalk doctor --self-test --json
```

普通 `doctor` 只探测本机会话能力。`--self-test` 额外启动临时 Xvfb、D-Bus 和 GTK 3 窗口，用安装包的输入辅助程序验证中文、表情、粘贴和键盘映射恢复。退出码 0 表示通过，1 表示失败，2 表示缺少依赖，详见 `isolatedX11`。即使宿主运行 Wayland，这一步也只验证隔离 X11。分享诊断时只复制 JSON 对象，调试版启动日志可能包含本机调试地址。

Ubuntu 自检需要 `python3-gi gir1.2-gtk-3.0 xvfb xauth dbus-x11 xdotool xclip x11-xserver-utils`。这些是可选测试依赖。

## 哪些用例使用独立系统镜像

| 执行入口 | 运行位置 | 覆盖范围 |
| --- | --- | --- |
| `make test-compatibility` | 当前系统的私有显示和会话总线 | Xvfb、桌面应用、Fcitx5、嵌套 GNOME Shell 和 KWin、无头 Sway |
| `make test-compatibility-kde` | 当前系统的私有 KWin 和 XWayland | GTK 和 Firefox 原生 Wayland 窗口，单独验证无插件 Portal 路径 |
| `make test-compatibility-vm` | 每个发行版独立的 QEMU/KVM 实例 | 该系统的运行库、Xvfb、GTK 和 Qt。每台机器执行同一组 15 项 X11 测试 |

标准矩阵和 KVM 测试分开执行。报告的系统名称和运行位置一起看，避免将宿主机上的嵌套桌面结果算作每个发行版的完整桌面验证。

## 运行标准桌面矩阵

在 Linux x86_64 上用普通用户从仓库根目录运行。需要 Flutter、CMake 和项目的构建依赖。Ubuntu 的完整核心包列表见 [CI 配置](../.github/workflows/compatibility.yml)。应用测试使用已安装的原生程序，沙箱版应用可能无法访问临时配置或测试页。

```bash
# 严格运行标准矩阵，重复次数只影响 X11 连续输入用例
make test-compatibility COMPAT_ARGS="--strict --repeat 100"
# 只运行 CI 核心组，保留上一步的完整报告
make test-compatibility COMPAT_ARGS="--suite x11 fcitx5 --strict --out build/compat/core"
# 已构建且代码未变时，可单独重测
python3 tests/compatibility/run.py --suite gnome kwin sway sway-paste --strict --out build/compat/wayland
tests/compatibility/nextalk-test inject '样本 Nextalk 😀' --backend xtest
```

`make compatibility-build` 在 `build/compat/app` 构建独立 Flutter 调试程序，系统具备 Fcitx5 开发库时另编译插件。改动 Dart 或原生代码后需重新构建。测试程序调用生产 `TextInjectionService`，用固定样本替代麦克风、识别和润色，不注册全局控制入口。每组使用独立的临时 HOME、运行目录、会话总线和显示服务。桌面进程仍运行在当前用户下，可能访问网络。自定义样本会进入命令行和进程参数，只使用无敏感信息的测试文字。

| 组 | 验证内容 |
| --- | --- |
| x11 | GTK 3/4、Qt 5/6 文本读回，Unicode 键位恢复，多行、千字、万字、连续输入，失焦、取消、富文本保护和剪贴板被接管 |
| apps | GNOME Terminal 的原始输入流、Firefox 和 Chrome/Chromium 本地网页文本框、VS Code 保存的文件。终端运行接收器，不执行样本文字 |
| fcitx5 | 独立 Fcitx5 实例加载本次构建的插件，无焦点时拒绝提交，有焦点时从 GTK 3 读回；`moved` 由应用记住第一个窗口，切到第二个窗口后拒绝提交，切回后提交一次；再连续提交多次，核对完整拼接结果 |
| gnome | 在嵌套 GNOME Shell 中加载仓库的扩展，向原生 Wayland 窗口提交并读回；再核对窗口不变时提交、换了窗口时明确拒绝、不核对时提交到当前窗口；最后连续提交多次，核对完整拼接结果 |
| kwin | 在嵌套 KWin 中确认 GTK 3 窗口和 Fcitx5 输入上下文均已获焦，再经插件提交并逐字读回 |
| kwin-firefox | 移除 Firefox 进程的 DISPLAY，使用原生 Wayland 普通窗口并关闭测试浏览器的 Wayland 代理，经 Fcitx5 提交，用 AT-SPI 确认活动窗口后从网页输入框直接读回内容 |
| sway | 无头 Sway 下验证自动模式的短文本直输 |
| sway-paste | 通过标准键盘映射和 Wayland 原生剪贴板提交多行文本，验证内容、恢复、富文本保护和用户接管 |

扩展矩阵按需安装 GNOME Shell、KWin、Sway、XWayland、wtype、wl-clipboard、AT-SPI 和目标应用。浏览器用例只在 127.0.0.1 的随机端口提供临时测试页。页面用一次性地址回传焦点状态和固定样本文本，测试结束后关闭服务。Firefox 只使用当前测试新建的临时配置，关闭首次启动通知和数据提交，不读取个人配置或写入条款接受记录。Firefox 启动 30 秒内未请求测试页时，用新的临时配置重启一次，次数记录在 `browser_starts`。网页取得焦点后才允许提交，失焦、提交失败、读回超时均不重试。Fcitx5 用例在隔离总线上通过 Controller1.DebugInfo 确认目标输入上下文，不通过重发解决焦点竞争。

单独验证 KWin、Firefox 和插件可运行以下命令。两种 KWin 用例默认需要插件，应用组的 Firefox 在 X11 下使用 XTest。

```bash
python3 tests/compatibility/run.py --suite kwin kwin-firefox apps fcitx5 --strict --out build/compat/kde
```

## 单独运行 KDE 无插件输入

在仓库根目录执行以下命令。该目标跳过插件构建，在私有 Xvfb、会话总线、KWin 和 XWayland 中单独测试 GTK 3 和 Firefox。它不需要切换登录桌面，也不会连接当前桌面的 Fcitx5。

```bash
make test-compatibility-kde
cat build/compat/kde-portal/report.md
```

除核心构建依赖外，Ubuntu 24.04 测试环境使用 `kwin-wayland xwayland xdg-desktop-portal xdg-desktop-portal-kde qtwayland5 plasma-framework wl-clipboard at-spi2-core gir1.2-atspi-2.0` 和可直接启动的原生 Firefox。若使用项目本地解压的 KDE 软件包，保持其 usr 和 etc 目录结构，放在 `build/compat/deps/` 下。测试不会为你安装系统包。

驱动在 XWayland 上运行，两种接收器均使用原生 Wayland。测试要求 Portal 返回键盘权限，且实际提交后端为 `portal`，输入框内容逐字相同。GTK 还验证纯文本恢复、富文本保护、外部复制优先，Firefox 验证空剪贴板恢复。查看同目录的 `results.json` 获取逐项证据。缺少应用、权限或读回不符均无法通过严格模式。

无头测试只请求本次键盘会话，不模拟点击系统授权按钮。部分 KDE 后端会直接授予隔离会话，要求人工确认的版本请改用下面的可见桌面命令。

```bash
python3 tests/compatibility/run.py --suite kwin kwin-firefox --portal --strict --out build/compat/kde-interactive
```

可见模式需要外层 X11 或 XWayland、Xephyr、对应的桌面 Portal 服务。运行 `python3 tests/compatibility/run.py --suite gnome --portal --strict` 或将 `gnome` 换为 `kwin`、`kwin-firefox`。KDE 需要 `xdg-desktop-portal-kde`。这条路径不会启动测试插件，先检查 RemoteDesktop 是否提供键盘，再请求授权。只在嵌套测试窗口中确认请求。拒绝、超时或服务不可用将导致测试失败。默认矩阵和 CI 不请求授权。

## 复测两条容易混淆的路径

先运行 `make compatibility-build`。每轮使用独立输出目录，避免新结果覆盖上次的失败证据。下面的循环遇到失败会停止，保留失败轮次。

```bash
(
  for n in 1 2 3 4 5; do
    python3 tests/compatibility/run.py --suite kwin-firefox --headless-portal \
      --strict --out "build/compat/recheck-$n/firefox" || exit 1
    python3 tests/compatibility/run.py --suite sway --mode paste \
      --strict --out "build/compat/recheck-$n/sway" || exit 1
  done
)
```

- **Firefox**。只传 `--suite kwin-firefox` 会走 Fcitx5。加 `--headless-portal` 才是无插件路径。先确认网页输入框获焦，再核对 AT-SPI 活动窗口。测试页直接回传输入框的值，避免窗口标题更新滞后。
- **Sway**。默认 `--suite sway` 用 `wtype` 直输短文本。`--mode paste` 强制对同一样本使用粘贴，`--suite sway-paste` 则使用更长的多行样本。原生辅助程序使用标准 V 键位，在 GTK 异步读取期间保持剪贴板内容可用。

## 读懂结果和日志

先看 `report.md`，再看同目录的 `results.json`。报告由本地运行生成，未随仓库提交。使用 `--out` 可保留不同轮次。

| 测试入口 | 默认报告目录 |
| --- | --- |
| 标准矩阵 | `build/compat/reports/` |
| KDE 无插件 | `build/compat/kde-portal/` |
| 虚拟机 | `build/compat/vm/ubuntu/`、`build/compat/vm/debian/` |

默认模式出现失败或全部跳过时返回非零。`--strict` 还会拒绝任何跳过和部分验证。判断覆盖范围时一起核对 `system`、`environment` 和 `summary`。P50、P95 只统计读回校验通过的提交调用，不含 ASR、启动和读回耗时。CPU 用时和峰值内存来自调试驱动的 `/proc` 数据，不能推算发布版资源消耗。

### 对照测试阶段和应用日志

失败行的 `stage` 标出测试执行到哪一步，例如 `authorize`、`focus`、`submit`、`readback` 或 `restore`。到达驱动后，可在 JSON 中按 `trace_id` 找到该次提交，结合 `mode`、`expected`、`outcome` 和 `steps` 查看实际后端、阶段结果和耗时。重复测试保留最后一次主提交的阶段明细，全部成功提交的耗时样本在 `samples_ms`。用例在启动或授权阶段失败时可能没有提交 ID。

`diagnostic` 给出提交过程中的异常或保护原因。失焦拦截等用例期望手动处理，出现该字段也可能通过。测试驱动直接使用正式输入服务的阶段记录，隔离会话的 ID 与日常桌面上的提交相互独立。排查正式应用时参见[导出本地诊断报告](linux-input.md#输入日志与诊断报告)。

### 失败时从哪里查起

| 现象或字段 | 排查步骤 |
| --- | --- |
| `case=session` 或没有后端记录 | 先读 `reason` 和该组的 `<suite>.log`，确认驱动、合成器和接收程序能启动。虚拟机改查 `prepare.log` 或 `test.log` |
| KDE 无插件用例没有取得键盘权限 | 检查 KDE Portal 后端和 RemoteDesktop 键盘能力。如果桌面要求交互，改用可见模式 |
| Firefox 还没有输入焦点 | `page_loaded` 表示浏览器已请求测试页，`page_reported` 表示脚本已回传状态。两项均为真时检查输入框焦点和 AT-SPI 窗口状态 |
| `keyboard_authorized=true`，但未确认焦点 | 核对网页是否就绪、是否有首次启动弹窗，以及 AT-SPI 是否能找到活动窗口。缺少某个字段只表示没有记录该检查 |
| `outcome=submitted`，用例仍然失败 | 对照 `expected_chars`、`received_chars` 和 `exact`。后端接受提交后，接收器仍需逐字校验。长度相同也可能内容不同 |
| `outcome=uncertain` | 无法确认是否送达，先看目标内容，避免直接重发造成重复输入 |
| 已读回文字但剪贴板检查失败 | 查看 `clipboard_restored`、`rich_protected` 和 `takeover_preserved`，区分恢复失败、覆盖富文本和覆盖用户新复制内容 |

可用以下命令筛出未通过的用例，只显示排查所需的字段。将文件路径换成对应测试的 `results.json`。

```bash
python3 - build/compat/reports/results.json <<'PYTHON'
import json, sys
with open(sys.argv[1], encoding="utf-8") as f:
    report = json.load(f)
print(report["system"], report["environment"], report["summary"])
keys = ("suite", "case", "status", "backend", "outcome", "stage", "trace_id", "diagnostic", "expected_chars", "received_chars")
for row in report["tests"]:
    if row["status"] != "passed":
        print({key: row[key] for key in keys if key in row})
PYTHON
```

安装 ImageMagick 后，默认样本失败时还会尝试保存隔离显示截图，纯 Wayland 窗口可能无法截取。分享故障时，优先提供复现命令、环境、失败用例、后端、结果和原因。先检查 `reason` 是否含有本机路径或命令参数。原始日志可能包含目标应用名、进程号、临时目录或调试地址，截图可能含输入文字。请先脱敏，不要直接上传整个 `build/compat/`。

### 持续集成

CI 只上传 JSON 和 Markdown 报告，不上传本地日志或截图。PR 和主分支运行 Flutter 测试、严格 X11 和 Fcitx5 回归，以及输入位置核对，周一、手动触发和 v 标签额外运行扩展矩阵、旧插件升级和多显示服务焦点测试。标签测试与发布工作流独立。

## 在其他发行版复测

宿主需有可访问的 /dev/kvm、qemu-system-x86_64、qemu-img 和 genisoimage。准备官方 x86_64 cloud-init qcow2 镜像，先核对发行方校验值。镜像路径需长期保留，写时复制快照依赖其原始内容。

```bash
python3 tests/compatibility/vm.py ubuntu --prepare /path/to/noble-server-cloudimg-amd64.img
python3 tests/compatibility/vm.py debian --prepare /path/to/debian-13-genericcloud-amd64.qcow2
make test-compatibility-vm
make test-compatibility-vm VM_PROFILES=debian
```

首次准备允许虚拟机联网安装依赖。后续从快照创建临时磁盘，断网启动，通过只读 ISO 传入同一份构建，以普通用户运行严格 X11 矩阵。报告在 `build/compat/vm/<发行版>/`。这些虚拟机覆盖发行版运行库和 X11 控件，不覆盖完整登录桌面。Ubuntu 24.04 和 Debian 13 已验证，Fedora 配置尚未验证。
