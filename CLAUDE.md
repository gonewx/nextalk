# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 回复语言

请用简体中文回复

## 项目概述

**Nextalk** 是一款专为 Linux 设计的高性能离线语音输入应用，采用 Flutter 前端 + Fcitx5 C++ 插件的混合架构。

核心特性:
- 语音识别默认离线 (Sherpa-onnx 流式双语模型)，可选 DeepSeek 云端识别
- 真透明无边框语音窗口：没有文字时是 3D 圆点，有文字时展开成卡片
- 通过 Unix Domain Socket 与 Fcitx5 通信实现文本上屏
- GNOME + ibus 桌面通过 GNOME Shell 扩展（IBus Panel）上屏，剪贴板作为最终回退
- 文本上屏链路（socket 提交 → Fcitx5 commitString）延迟 < 20ms

## 架构

项目采用 Monorepo 结构，包含两个通过 IPC 通信的独立进程:

```
nextalk/
├── docs/               # PRD、架构文档、UX 规范
├── scripts/            # DevOps 脚本
├── libs/               # 预编译动态库 (.so)
│   ├── libsherpa-onnx-c-api.so
│   └── libonnxruntime.so
├── addons/             # [后端] Fcitx5 C++ 插件
│   ├── fcitx5/
│   └── gnome/          # GNOME Shell 文本注入扩展
└── voice_capsule/      # [前端] Flutter 客户端
    ├── linux/          # CMakeLists.txt (链接配置)
    └── lib/
        ├── ffi/        # Dart FFI 绑定 (sherpa_ffi.dart, portaudio_ffi.dart)
        └── services/   # 业务逻辑 (sherpa_service.dart, fcitx_client.dart, model_manager.dart)
```

**IPC 协议**: Unix Domain Socket (`$XDG_RUNTIME_DIR/nextalk-fcitx5.sock`)
- 格式: `[4字节长度 LE] + [UTF-8 文本]`
- v0.9.0 起另有扩展帧（长度最高位为 1），用于记住和核对输入位置，详见 `docs/architecture_zh.md` §4.1.1

**FFI 架构**: 零拷贝音频流水线
- libpulse-simple 采集（不可用时回退 PortAudio）-> Dart `Pointer<Float>` -> Sherpa 流式推理 (同一内存指针)

## 技术栈

| 组件 | 技术 |
| :--- | :--- |
| 前端 UI | Flutter 3.x+ (Dart) |
| ASR 引擎 | Sherpa-onnx (C-API via dart:ffi) |
| 音频采集 | libpulse-simple（主）/ PortAudio v19（回退），均经 dart:ffi |
| 后端插件 | C++17 (Fcitx5 插件) |
| 进程通信 | Unix Domain Socket |

## 开发命令

### Flutter 客户端 (voice_capsule/)

```bash
# 构建 Linux 应用
cd voice_capsule && flutter build linux

# 开发模式运行
cd voice_capsule && flutter run -d linux

# 运行测试
cd voice_capsule && flutter test
```

### Fcitx5 插件 (addons/fcitx5/)

```bash
# 编译插件
cd addons/fcitx5 && mkdir -p build && cd build && cmake .. && make

# 安装插件 (需要配置脚本)
./scripts/install_addon.sh
```

## 模型管理

模型采用"首次运行下载"策略:
- 存储路径: `~/.local/share/nextalk/models`
- 默认模型: Zipformer (`sherpa-onnx-streaming-zipformer-bilingual-zh-en`)
- 可选离线模型: SenseVoice、Qwen3-ASR 0.6B

## BMAD 工作流

项目初期使用 BMAD Method 管理，产品已进入发布和维护阶段（当前版本见 `version.yaml`）:
- Epics: `_bmad-output/epics.md`，Story 状态: `_bmad-output/implementation-artifacts/sprint-status.yaml`
- 较新的设计和实施计划: `docs/superpowers/specs/`、`docs/superpowers/plans/`
- `_bmad-output/bmm-workflow-status.yaml` 停在 2025-12-21，不反映当前进度

## 禁止行为

- 不要自作主张添加空行或进行"代码格式化"
- 不要创建 "chore: 添加空行" 类型的提交
- 只修改任务明确要求的内容

## 用户手工维护区域

<!--
在此区域添加您的个人项目笔记、配置、工作流程等内容
此区域内容不会被文档更新脚本覆盖
-->

- 如果遇到网络问题，请尝试使用网络代理 http://127.0.0.1:2080 访问

- 遇到反复无法修复的问题或有不熟悉的第三方库, 尝试使用 `mcp__deepwiki__ask_wiki_question` 工具，查阅最新的文档，以找到最正确的修复方法 。

- 本项目的 GitHub 仓库是 gonewx/nextalk；查 Sherpa-onnx 文档时用 k2-fsa/sherpa-onnx
---
