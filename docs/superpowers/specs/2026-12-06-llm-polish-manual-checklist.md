# 润色与翻译：实机验证清单

用途：Task 10 步骤 4 的手工验证。这些检查会向当前获得焦点的窗口键入文字，所以由人在真机上做，不由自动化代理执行。

## 准备

1. 安装或运行包含本分支的构建（`nextalk --version` 确认），首次运行已下载润色模型（设置 → 润色，或第一次按润色键后等下载完成）。
2. 打开一个文本编辑器（gedit、Kate 或任意可输入的文本框）并点一下，让光标在输入框里。
3. 快捷键：
   - Portal 模式：普通 `Super+Z`、润色 `Super+Shift+Z`、翻译需要在桌面快捷键设置里自己绑定。
   - 系统快捷键模式：润色绑定 `nextalk --toggle-polish`（或 `nextalk-toggle.sh toggle-polish`），翻译绑定 `nextalk --toggle-translate`（或 `nextalk-toggle.sh toggle-translate`）。没有绑定时可以在终端里执行这些命令代替按键（注意终端会抢走输入焦点，上屏检查请用绑定的快捷键）。
4. 在另一个终端观察子进程：`watch -n 1 'pgrep -a llama-server'`。

## A. Fcitx5 环境（开发机）

| # | 操作 | 预期 |
|---|------|------|
| A1 | 按普通键开始，说“嗯 今天天气不错”，再按普通键结束 | 上屏识别原文（经现有规则后处理），行为和延迟与改动前一致；`pgrep llama-server` 仍然没有结果（普通键不启动子进程） |
| A2 | 按润色键开始，说“明天三点开会，不对，四点开会”，再按润色键结束 | 胶囊进入“润色中”，原文后面实时追加结果；上屏润色后的文字（约为“明天四点开会。”）；此时 `pgrep -a llama-server` 有一个进程 |
| A3 | 按普通键开始，说一句话，按润色键结束 | 按结束键生效：上屏润色结果（这次要多等一次冷启动，约 1 到 4 秒） |
| A4 | 按润色键开始，说一段较长的话，按润色键结束，在胶囊“润色中”时按 Esc | 立即上屏**原文**，不上屏润色结果 |
| A5 | 按润色键开始，说话后结束，在“润色中”时再按一次润色键（或普通键） | 效果同 Esc：上屏原文，不开始新的录音 |
| A6 | 按翻译键开始，说中文一句话，按翻译键结束 | 上屏目标语言（默认 English）的译文 |
| A7 | 做完 A2 后，点托盘菜单“复制上一次原文”，在文本框里 `Ctrl+V` | 粘贴出最近一次上屏所对应的原文（未润色的文字）；没有可复制内容时该菜单项是灰的（刚启动、还没上屏过时检查） |
| A8 | 录音过程中按 Esc | 整段作废，什么都不上屏（不变） |
| A9 | 做完润色后空闲 10 分钟（不再触发任何录音），然后执行 `pgrep -a llama-server` | 没有输出（子进程已空闲退出）；再按一次润色键能重新启动并正常润色 |
| A10 | 润色模型文件不存在时（重命名 `~/.local/share/nextalk/models/polish/` 下的 gguf，测完改回）按润色键说一句话 | 上屏原文，有提示，并开始下载模型 |
| A11 | 引擎为流式 Zipformer、设置里打开“自动补标点”，用普通键连续口述约 2 分钟（几百字），观察胶囊预览 | 预览一直流畅，不卡顿、不掉帧；标点最多约 0.3 秒刷新一次，新说的字先不带标点、随后补上，已有文字不闪烁；结束后上屏全文带完整标点 |
| A12 | 先用润色键润色一次，`pgrep -a llama-server` 记下当前的 `-m`；在设置里把润色模型换成另一个（两个模型都已下载），不重启 Nextalk，再用润色键录一句话 | 这次润色用的是新模型：`pgrep -a llama-server` 只有一个进程，其 `-m` 指向新模型文件，旧进程已不存在 |
| A13 | 引擎为流式 Zipformer，先在设置里关闭“自动补标点”并重启 Nextalk，再在设置里打开它，不重启，用普通键录一句话 | 第一次录音就带标点（首次打开时会在后台下载标点模型，下载完成后生效） |
| A14 | 在设置里点“下载模型”下载润色模型，下载进行中点“完成”关闭设置窗口，然后用普通键录一句话 | 设置窗口能立即关闭；录音不被阻止；下载在后台继续，重新打开设置后显示“已下载” |

## B. GNOME + ibus 环境（Fedora 43 虚拟机）

访问方式见项目记忆 `fedora43-vm-access.md`（SSH 端口 22220 + 专用密钥，QEMU monitor 截屏和键盘；不要用 `pkill -f` 杀窗口）。需要先在虚拟机里装本分支构建的包（含 `llama-server`，打包前要运行过 `scripts/fetch-llama.sh`）并启用随包的 GNOME Shell 扩展。

| # | 操作 | 预期 |
|---|------|------|
| B1 | 在虚拟机里点开一个文本输入框（原生 Wayland 应用和 XWayland 应用各试一个），用润色键录一句话并结束 | 润色结果经 GNOME 扩展（IBus Panel）上屏；输入框里出现润色后的文字 |
| B2 | 用翻译键录一句话并结束 | 译文经 GNOME 扩展上屏 |
| B3 | 没有任何输入焦点时做一次润色 | 结果回退到剪贴板，胶囊提示已复制 |

## P. Portal 模式升级（旧版本升级到本分支）

| # | 操作 | 预期 |
|---|------|------|
| P1 | 在已用 Portal 模式绑定过 `Super+Z` 的旧版本上安装本分支的包并启动；弹出新的快捷键授权对话框（新增润色、翻译快捷键）时点“取消” | 记录实际现象：`Super+Z` 是否仍能开始和结束录音；润色键是否可用。若 `Super+Z` 失效，记下桌面环境、对话框内容和日志，本轮不改代码 |

## C. 进程清理（`kill -9`）

| # | 操作 | 预期 |
|---|------|------|
| C1 | 按润色键开始录音触发子进程启动，`pgrep -a llama-server` 确认有进程，记下 PID；`cat $XDG_RUNTIME_DIR/nextalk-llm.pid` 应是同一个 PID | 子进程在运行，pid 文件存在 |
| C2 | `pkill -9 -x nextalk`（只杀 Nextalk；用 `pgrep -a nextalk` 确认进程名和 PID，必要时 `kill -9 <PID>`） | Nextalk 消失；`llama-server` 可能残留（`pgrep -a llama-server` 仍有结果），这正是要验证的场景 |
| C3 | 重新启动 Nextalk（`nextalk`），再按一次润色键触发子进程启动，然后执行 `pgrep -a llama-server` | 只有一个新的 `llama-server`，旧 PID 已不存在（`ls /proc/<旧PID>` 失败）；`$XDG_RUNTIME_DIR/nextalk-llm.sock` 是新进程的 |
| C4 | 正常退出 Nextalk（托盘菜单“退出”），执行 `pgrep -a llama-server; ls $XDG_RUNTIME_DIR/nextalk-llm.*` | `pgrep` 没有输出，没有残留的 sock 和 pid 文件 |
| C5 | 按润色键让子进程启动，然后 `kill -9 <Nextalk PID>`（或 `pkill -9 -x nextalk`）；重新启动 Nextalk，**不按润色键**，等几秒后执行 `pgrep -a llama-server` | 没有输出：应用启动时已在后台清理残留的 `llama-server` |
| C6 | 按润色键让子进程启动，然后 `pkill -x nextalk`（SIGTERM，不加 `-9`）；几秒后执行 `pgrep -a nextalk; pgrep -a llama-server` | 两者都没有输出：Nextalk 收到 SIGTERM 后先结束子进程（最多 3 秒）再退出 |
| C7 | 自己在终端运行一个 `llama-server`（任意模型和端口），然后按 C5 的步骤杀掉并重启 Nextalk | 自己运行的 `llama-server` 不受影响，仍在运行 |

## D. 发布前打包检查（发布门槛）

在主检出目录（不是 worktree）里按计划 Task 9 步骤 4 构建三种包并检查内容，任何一项不通过都不能发布。

| # | 操作 | 预期 |
|---|------|------|
| D1 | `scripts/fetch-llama.sh`，然后 `./scripts/docker-build.sh`（或项目现有的打包入口）构建 deb、rpm、Arch 三种包 | 三个包都构建成功 |
| D2 | `dpkg -c dist/*.deb \| grep llama`；`dpkg -I dist/*.deb \| grep Depends` | 有 `./opt/nextalk/lib/llama/llama-server`，权限 `-rwxr-xr-x`；有 `libllama-server-impl.so`、`libggml-cpu-*.so`，没有 `libllama-cli-impl.so` 等其他工具的库；Depends 含 `libc6 (>= 2.34)`、`libgomp1`、`libssl3` |
| D3 | `rpm -qlp dist/*.rpm \| grep llama`；`rpm -qRp dist/*.rpm` | 文件同 D2；依赖含 `glibc >= 2.34`、`libgomp`、`openssl-libs` |
| D4 | `tar -tf dist/*.pkg.tar.zst \| grep llama`；`tar -xOf dist/*.pkg.tar.zst .PKGINFO \| grep depend` | 文件同 D2；依赖含 `openssl`、`gcc-libs` |
| D5 | 在一台装好包的机器上，从任意目录执行 `ldd /opt/nextalk/lib/llama/llama-server \| grep 'not found'` 和 `/opt/nextalk/lib/llama/llama-server --version` | 第一条没有输出；第二条打印固定的版本号 |

## 记录

每项写通过或失败；失败时附上现象和 `~/.local/share/nextalk/` 或终端里的日志。
