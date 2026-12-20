# 第三方组件许可证 / Third-party licenses

Nextalk 本身使用 MIT 许可证（见 `LICENSE`）。安装包里的第三方原生库如下，许可证原文在本目录。
Nextalk itself is MIT-licensed (see `LICENSE`). The native libraries in the packages are listed below, with their license texts in this directory.

| 组件 / Component | 版本 / Version | 许可证 / License | 原文 / Text | 源码 / Source |
|---|---|---|---|---|
| Wayland 虚拟键盘协议 | v1 | MIT | `wayland-protocols.txt` | https://github.com/atx/wtype/blob/master/protocol/virtual-keyboard-unstable-v1.xml |
| Wayland 数据控制协议 | v1 | 协议自带许可 | `wayland-protocols.txt` | https://github.com/swaywm/wlr-protocols/blob/master/unstable/wlr-data-control-unstable-v1.xml |
| sherpa-onnx (`libsherpa-onnx-c-api.so`) | 2.0.1 | Apache-2.0 | `Apache-2.0.txt` | https://github.com/k2-fsa/sherpa-onnx |
| ├ kaldi-native-fbank | 1.22.4 | Apache-2.0 | `Apache-2.0.txt` | https://github.com/csukuangfj/kaldi-native-fbank |
| ├ kaldi-decoder | 0.3.0 | Apache-2.0 | `Apache-2.0.txt` | https://github.com/k2-fsa/kaldi-decoder |
| ├ kaldifst | 1.8.0 | Apache-2.0 | `Apache-2.0.txt` | https://github.com/k2-fsa/kaldifst |
| ├ simple-sentencepiece | 0.7 | Apache-2.0 | `Apache-2.0.txt` | https://github.com/pkufool/simple-sentencepiece |
| ├ OpenFst | 1.8.5 | Apache-2.0 | `openfst.txt`, `Apache-2.0.txt` | https://github.com/csukuangfj/openfst |
| ├ Eigen | 5.0.1 | MPL-2.0 (部分 / parts: BSD, MINPACK) | `eigen-MPL-2.0.txt`, `eigen-other.txt` | https://gitlab.com/libeigen/eigen/-/tree/5.0.1 |
| ├ KISS FFT | febd4ca | BSD-3-Clause | `kissfft.txt` | https://github.com/mborgerding/kissfft |
| ├ hclust-cpp | 2026-02-25 | BSD-2-Clause | `hclust-cpp.txt` | https://github.com/csukuangfj/hclust-cpp |
| ├ utf8proc | 2.12.0 | MIT | `utf8proc.txt` | https://github.com/JuliaStrings/utf8proc |
| └ nlohmann/json | 3.12.0 | MIT | `nlohmann-json.txt` | https://github.com/nlohmann/json |
| ONNX Runtime (`libonnxruntime.so`) | 1.28.2 | MIT | `onnxruntime.txt`, `onnxruntime-ThirdPartyNotices.txt` | https://github.com/microsoft/onnxruntime |
| PortAudio (`libportaudio.so.2`) | 19.6.0 | MIT | `portaudio.txt` | https://www.portaudio.com |
| llama.cpp (`lib/llama/`) | b13024 | MIT | `/opt/nextalk/lib/llama/LICENSE` | https://github.com/ggml-org/llama.cpp |
| ├ cpp-httplib | b13024 | MIT | `cpp-httplib.txt` | https://github.com/yhirose/cpp-httplib |
| ├ nlohmann/json | b13024 | MIT | `nlohmann-json.txt` | https://github.com/nlohmann/json |
| └ xxHash | b13024 | BSD-2-Clause | `xxhash.txt` | https://github.com/Cyan4973/xxHash |

Flutter 和 Dart 依赖的许可证在 `/opt/nextalk/data/flutter_assets/NOTICES.Z`（gzip 格式）。
Licenses of Flutter and the Dart packages are in `/opt/nextalk/data/flutter_assets/NOTICES.Z` (gzip).

Nextalk 源码中的 `sherpa_onnx_bindings.dart`、`sherpa_vad_bindings.dart`、`sherpa_offline_bindings.dart` 改编自 sherpa-onnx，使用 Apache-2.0。
In the Nextalk source, `sherpa_onnx_bindings.dart`, `sherpa_vad_bindings.dart` and `sherpa_offline_bindings.dart` are adapted from sherpa-onnx and stay under Apache-2.0.
