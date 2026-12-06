# 原生库版本信息

| 库 | 版本 |
|---|---|
| sherpa-onnx | v2.0.1 |
| onnxruntime | 1.28.2（随 sherpa-onnx 发布包提供） |

**下载日期**: 2026-10-31
**来源**: https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.1/sherpa-onnx-v2.0.1-linux-x64-shared.tar.bz2

## SHA256 校验和

| 文件 | SHA256 |
|------|--------|
| libsherpa-onnx-c-api.so | `96bf5232fb2d6c9600c69430d6d029fd722e0924c01885685815e2fbcf0af196` |
| libonnxruntime.so | `4b3607aebd1784b26b6f9b20e4bd974c7ab8287043e4d095cb7d2cb40b5e566e` |

**校验日期**: 2026-10-31 （本地校验）

**布局依据**: https://github.com/k2-fsa/sherpa-onnx/blob/v2.0.1/sherpa-onnx/c-api/c-api.h

## llama.cpp (llama-server)

| 项 | 值 |
|---|---|
| 版本 | b13024（commit `2ed8d0971`，支持 qwen35 架构） |
| 来源 | https://github.com/ggml-org/llama.cpp/releases/download/b13024/llama-b13024-bin-ubuntu-x64.tar.gz |
| SHA256 | `a0a13d30a81bd6ed7d801f11567c6768a4b91eed237ea513b6cebabbf3520a46` |
| 获取方式 | `scripts/fetch-llama.sh b13024`（下载、校验、解压到 `libs/llama/`，该目录不入库） |
| 安装位置 | `/opt/nextalk/lib/llama/`（`llama-server` 与 `libllama*`/`libggml*`，含各 CPU 变体；不含其他命令行工具的 `libllama-*-impl.so`，只保留 `libllama-server-impl.so`） |
| 运行依赖 | GLIBC 2.34、GLIBCXX 3.4.30（GCC 12 的 libstdc++）、`libssl.so.3`/`libcrypto.so.3`、`libgomp.so.1` |

**下载日期**: 2026-12-06
**说明**: 官方多 CPU 变体构建（`libggml-cpu-*.so` 运行时自动选择）。`llama-server` 的 RUNPATH 为 `$ORIGIN`，`LlamaServerProcess` 另外设置了 `LD_LIBRARY_PATH`。
