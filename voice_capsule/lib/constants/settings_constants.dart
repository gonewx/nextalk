import 'dart:io';

import 'package:flutter/foundation.dart';

/// 模型类型枚举 (版本选择)
enum ModelType {
  /// int8 量化版本 (更快，内存占用更小)
  int8,

  /// 标准版本 (更准确)
  standard,
}

/// ASR 引擎类型枚举 (Story 2-7)
enum EngineType {
  /// Zipformer 流式引擎 (边听边识别，低延迟)
  zipformer,

  /// SenseVoice 离线引擎 (VAD 分段后识别，高精度)
  sensevoice,

  /// Qwen3-ASR 0.6B 离线引擎（VAD 分段）
  qwen3Asr,

  /// DeepSeek 云端识别
  deepseek,
}

/// 设置服务常量
class SettingsConstants {
  SettingsConstants._();

  // ===== SharedPreferences 键名 =====

  /// 键名前缀
  static const String keyPrefix = 'nextalk_';

  /// 模型类型键名 (Zipformer 版本: int8 | standard)
  static const String keyModelType = '${keyPrefix}model_type';

  /// 引擎类型键名 (Story 2-7: zipformer | sensevoice | qwen3_asr | deepseek)
  static const String keyEngineType = '${keyPrefix}engine_type';

  /// 新安装、还没有选过引擎时使用的引擎；有这个键表示启动时曾经一个本地模型都没有
  static const String keyUnsavedEngine = '${keyPrefix}unsaved_engine';

  /// 上次启动或选择引擎时配置文件里的引擎名 (没有写时为空)；与现在的不同说明用户改过文件
  static const String keyYamlEngine = '${keyPrefix}yaml_engine';

  /// 音频输入设备名称键名 (Story 3-9)
  static const String keyAudioInputDevice = '${keyPrefix}audio_input_device';

  // ===== 配置文件路径 =====

  /// XDG 配置目录
  static String get configHome {
    final xdgConfig = Platform.environment['XDG_CONFIG_HOME'];
    if (xdgConfig != null && xdgConfig.isNotEmpty) return xdgConfig;
    final home = Platform.environment['HOME']!;
    return '$home/.config';
  }

  /// Nextalk 配置目录
  static String get configDir => '$configHome/nextalk';

  /// 设置文件路径
  static String get settingsFilePath => '$configDir/settings.yaml';

  // ===== 默认值 =====

  /// 默认模型类型 (Zipformer 版本)
  static const ModelType defaultModelType = ModelType.standard;

  /// 默认引擎类型 (默认推荐 Zipformer 流式引擎)
  static const EngineType defaultEngineType = EngineType.zipformer;

  /// SenseVoice 默认配置: 是否启用逆文本正则化 (ITN)
  static const bool defaultSenseVoiceUseItn = true;

  /// SenseVoice 默认配置: 语言 (auto 自动检测)
  static const String defaultSenseVoiceLanguage = 'auto';

  /// 默认音频输入设备 (Story 3-9: "default" 表示使用系统默认设备)
  static const String defaultAudioInputDevice = 'default';

  // ===== 配置文件模板 =====

  /// 检测系统是否为中文环境
  static bool get isChineseLocale {
    final lang = Platform.environment['LANG'] ?? '';
    final lcAll = Platform.environment['LC_ALL'] ?? '';
    final lcMessages = Platform.environment['LC_MESSAGES'] ?? '';
    return lang.startsWith('zh') ||
        lcAll.startsWith('zh') ||
        lcMessages.startsWith('zh');
  }

  /// 获取当前语言环境的配置文件模板
  static String get defaultSettingsYaml => settingsYaml(zh: isChineseLocale);

  @visibleForTesting
  static String settingsYaml({required bool zh}) =>
      zh ? _settingsYamlZh : _settingsYamlEn;

  /// 中文配置文件模板
  static const String _settingsYamlZh = '''# Nextalk 设置文件
# 修改后重启应用生效

model:
  # ASR 引擎类型: zipformer | sensevoice | qwen3_asr | deepseek
  # zipformer: 流式识别 (默认推荐)，边听边识别，低延迟 (<200ms)
  # sensevoice: 离线识别，VAD 分段后识别，高精度，自动标点
  # qwen3_asr: 离线识别，Qwen3-ASR 0.6B，精度最高，多语言
  engine: zipformer

  # DeepSeek 云端：也可在托盘“DeepSeek 配置…”中设置并测试
  deepseek:
    api_key: ""

  # Zipformer 配置 (流式引擎)
  zipformer:
    # 模型版本 (INT8 或 Standard，默认 Standard) 在应用的“设置”里选择
    # 自定义模型下载地址 (留空使用默认地址)
    custom_url: ""

  # SenseVoice 配置 (离线引擎)
  sensevoice:
    # 是否启用逆文本正则化 (ITN)
    # true: 自动转换数字、日期等格式 (如 "一百二十三" → "123")
    use_itn: true

    # 识别语言: auto | zh | en | ja | ko | yue
    # auto: 自动检测语言
    language: auto

    # 自定义模型下载地址 (留空使用默认地址)
    custom_url: ""

  # Qwen3-ASR 0.6B 配置（离线引擎，需要 VAD）
  qwen3_asr:
    # 推理线程数，必须大于 0
    num_threads: 2
    # 每段最多生成的 token 数（1 到 512）
    max_new_tokens: 128
    # 热词以英文逗号分隔，例如 "Nextalk,语音输入"
    hotwords: ""
    # 自定义模型下载地址（留空使用默认地址）
    custom_url: ""

# 快捷键设置
# 请通过系统设置配置全局快捷键来触发 Nextalk：
#   GNOME: 设置 → 键盘 → 自定义快捷键 → 添加快捷键
#   KDE:   系统设置 → 快捷键 → 自定义快捷键
# 命令设置为: nextalk-toggle

# 音频设置
audio:
  # 输入设备名称
  # "default": 使用系统默认设备
  # 设备名称: 使用系统设置中显示的设备名 (如 "Built-in Audio Analog Stereo")
  #
  # 使用 nextalk audio 命令配置设备
  input_device: default

# 文本后处理 (自动纠错)，上屏前对识别结果进行修正
text:
  # Zipformer 流式结果自动补标点 (首次使用会后台下载约 62 MiB 标点模型)
  auto_punctuation: true
  # 总开关
  auto_correct: true
  # 全大写英文转小写 (Zipformer 输出 "HELLO" → "hello")
  normalize_case: true
  # 移除句首/标点后的填充词 (嗯、呃、um、uh)
  remove_fillers: true
  # 合并连续重复的英文单词 ("the the" → "the")
  remove_repeated_words: true
  # 中文语境下标点全角化、去除重复标点和多余空格
  normalize_punctuation: true
  # 中英文之间自动加空格 ("用Python写" → "用 Python 写")
  cjk_spacing: false
  # 去掉末尾句号 (适合在句子中间插入)
  strip_trailing_period: false
  # 自定义纠错词典: 错误写法: 正确写法 (英文忽略大小写，长词优先)
  replacements:
    # "next talk": "Nextalk"
    # "派森": "Python"

# 本地大模型润色/翻译 (llama-server 子进程，首次使用时下载约 1.3 GB 模型)
# 润色快捷键: Super+Shift+Z (Portal) 或命令 nextalk-toggle polish
# 翻译快捷键: 默认不绑定，命令 nextalk-toggle translate
polish:
  # 模型: 2b (默认，约 1.3 GB) | 0.8b (约 530 MB，更快但改口处理较弱)
  model: 2b
  # 翻译目标语言
  translate_to: English
  # 推理线程数 (默认取 CPU 核数的一半，范围 2-8；可设 1-64)
  # threads: 4
  # 空闲多少分钟后结束 llama-server (1-1440，默认 10)
  # idle_exit_minutes: 10
  # 首字超时秒数 (3-120，默认 20)：每个阶段 (润色、翻译) 从开始到出第一个字的上限，含冷启动；
  # 出字后连续 5 秒没有新内容，或超过 该值 + 字数×0.1 秒，也算超时；超时则上屏原文
  # timeout_seconds: 20
  # 超过该字数不润色，直接上屏原文
  # max_chars: 500
  # 使用自定义 GGUF 模型文件 (设置后忽略 model)
  # model_path: /path/to/model.gguf
''';

  /// English settings template
  static const String _settingsYamlEn = '''# Nextalk Settings
# Restart the app after making changes

model:
  # ASR engine type: zipformer | sensevoice | qwen3_asr | deepseek
  # zipformer: Streaming recognition (recommended), real-time, low latency (<200ms)
  # sensevoice: Offline recognition, VAD segmented, high accuracy, auto punctuation
  # qwen3_asr: Offline recognition, Qwen3-ASR 0.6B, best accuracy, multilingual
  engine: zipformer

  # DeepSeek cloud: configure and test using the tray settings window
  deepseek:
    api_key: ""

  # Zipformer configuration (streaming engine)
  zipformer:
    # Choose the model variant (INT8 or Standard, default Standard) in the app's Settings
    # Custom model download URL (leave empty for default)
    custom_url: ""

  # SenseVoice configuration (offline engine)
  sensevoice:
    # Enable Inverse Text Normalization (ITN)
    # true: Auto-convert numbers, dates, etc. (e.g., "one two three" → "123")
    use_itn: true

    # Recognition language: auto | zh | en | ja | ko | yue
    # auto: Auto-detect language
    language: auto

    # Custom model download URL (leave empty for default)
    custom_url: ""

  # Qwen3-ASR 0.6B configuration (offline engine, requires VAD)
  qwen3_asr:
    # Inference threads, must be greater than 0
    num_threads: 2
    # Maximum tokens generated per segment (1 to 512)
    max_new_tokens: 128
    # Hotwords separated by commas, e.g. "Nextalk,GitHub"
    hotwords: ""
    # Custom model download URL (leave empty for default)
    custom_url: ""

# Hotkey Settings
# Configure global hotkey via system settings to trigger Nextalk:
#   GNOME: Settings → Keyboard → Custom Shortcuts → Add Shortcut
#   KDE:   System Settings → Shortcuts → Custom Shortcuts
# Set command to: nextalk-toggle

# Audio Settings
audio:
  # Input device name
  # "default": Use system default device
  # Device name: Use the device name shown in system settings (e.g., "Built-in Audio Analog Stereo")
  #
  # Use 'nextalk audio' command to configure device
  input_device: default

# Text post-processing (auto-correction) applied before committing text
text:
  # Auto punctuation for streaming Zipformer results (downloads a ~62 MiB model in the background on first use)
  auto_punctuation: true
  # Master switch
  auto_correct: true
  # Lowercase all-caps English (Zipformer outputs "HELLO" → "hello")
  normalize_case: true
  # Remove standalone filler words (um, uh, 嗯, 呃)
  remove_fillers: true
  # Collapse repeated English words ("the the" → "the")
  remove_repeated_words: true
  # Full-width punctuation in Chinese context, drop duplicate punctuation/spaces
  normalize_punctuation: true
  # Insert a space between Chinese and Latin text ("用Python写" → "用 Python 写")
  cjk_spacing: false
  # Drop the trailing period (handy when inserting mid-sentence)
  strip_trailing_period: false
  # Custom correction dictionary: wrong: right (English is case-insensitive, longest match first)
  replacements:
    # "next talk": "Nextalk"
    # "get hub": "GitHub"

# Local LLM polish/translate (llama-server subprocess; downloads a ~1.3 GB model on first use)
# Polish hotkey: Super+Shift+Z (Portal) or command nextalk-toggle polish
# Translate hotkey: unbound by default, command nextalk-toggle translate
polish:
  # Model: 2b (default, ~1.3 GB) | 0.8b (~530 MB, faster but weaker at self-corrections)
  model: 2b
  # Translation target language
  translate_to: English
  # Inference threads (default: half the CPU cores, 2-8; accepts 1-64)
  # threads: 4
  # Minutes of idleness before llama-server exits (1-1440, default 10)
  # idle_exit_minutes: 10
  # Time-to-first-token timeout in seconds (3-120, default 20) for each stage (polish, translate), including cold start;
  # once text flows, 5 s without new text, or more than this value + 0.1 s per character, also times out; on timeout the original text is committed
  # timeout_seconds: 20
  # Texts longer than this many characters are committed as-is without polishing
  # max_chars: 500
  # Use a custom GGUF model file (model is ignored when set)
  # model_path: /path/to/model.gguf
''';
}
