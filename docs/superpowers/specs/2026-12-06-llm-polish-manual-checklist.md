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

## B. GNOME + ibus 环境（Fedora 43 虚拟机）

访问方式见项目记忆 `fedora43-vm-access.md`（SSH 端口 22220 + 专用密钥，QEMU monitor 截屏和键盘；不要用 `pkill -f` 杀窗口）。需要先在虚拟机里装本分支构建的包（含 `llama-server`，打包前要运行过 `scripts/fetch-llama.sh`）并启用随包的 GNOME Shell 扩展。

| # | 操作 | 预期 |
|---|------|------|
| B1 | 在虚拟机里点开一个文本输入框（原生 Wayland 应用和 XWayland 应用各试一个），用润色键录一句话并结束 | 润色结果经 GNOME 扩展（IBus Panel）上屏；输入框里出现润色后的文字 |
| B2 | 用翻译键录一句话并结束 | 译文经 GNOME 扩展上屏 |
| B3 | 没有任何输入焦点时做一次润色 | 结果回退到剪贴板，胶囊提示已复制 |

## C. 进程清理（`kill -9`）

| # | 操作 | 预期 |
|---|------|------|
| C1 | 按润色键开始录音触发子进程启动，`pgrep -a llama-server` 确认有进程，记下 PID；`cat $XDG_RUNTIME_DIR/nextalk-llm.pid` 应是同一个 PID | 子进程在运行，pid 文件存在 |
| C2 | `pkill -9 -x nextalk`（只杀 Nextalk；用 `pgrep -a nextalk` 确认进程名和 PID，必要时 `kill -9 <PID>`） | Nextalk 消失；`llama-server` 可能残留（`pgrep -a llama-server` 仍有结果），这正是要验证的场景 |
| C3 | 重新启动 Nextalk（`nextalk`），再按一次润色键触发子进程启动，然后执行 `pgrep -a llama-server` | 只有一个新的 `llama-server`，旧 PID 已不存在（`ls /proc/<旧PID>` 失败）；`$XDG_RUNTIME_DIR/nextalk-llm.sock` 是新进程的 |
| C4 | 正常退出 Nextalk（托盘菜单“退出”），执行 `pgrep -a llama-server; ls $XDG_RUNTIME_DIR/nextalk-llm.*` | `pgrep` 没有输出，没有残留的 sock 和 pid 文件 |

## 记录

每项写通过或失败；失败时附上现象和 `~/.local/share/nextalk/` 或终端里的日志。
